%% Signed record format and topic rules. No process or transport state.
-module(ba_gossip_record).
-export([sign/5,check/3,topic/1,alive/3,alive/4,valid_time/2,delivery/1,forwarding/1,retained/1]).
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

alive(Topic,Rev,Now) ->
    case maps:get(lifetime,topic(Topic)) of infinity -> true;Life -> Rev+Life>Now end.
%% Session-wide requests and answers carry their signed absolute deadline.
alive(<<"collect_request:",_/binary>>=Topic,#{<<"expires_ms">> := End},Rev,Now) ->
    alive(Topic,Rev,Now) andalso End>Now andalso End>=Rev andalso End-Rev=<ba_quiescence:max_ms();
alive(<<"collect_answer:",_/binary>>=Topic,#{<<"expires_ms">> := End},Rev,Now) ->
    alive(Topic,Rev,Now) andalso End>Now andalso End>=Rev andalso End-Rev=<ba_quiescence:max_ms();
alive(Topic,_,Rev,Now) -> alive(Topic,Rev,Now).
%% ---- Records (pure) ----------------------------------------------------------------
%% A COSE_Sign1 (ba_cose) in CBOR. The subject is sent only for records
%% addressed to one Device; otherwise the topic says whose it is (the
%% author's own, or the Session's).
sign(#{session := Session,join := Join},Author,Private,{Subject,Topic,Value},Rev) ->
    ok=valid(Author,Subject,Topic,Value,Session),
    Base=#{<<"author">> => Author,<<"join">> => Join,<<"topic">> => Topic,<<"value">> => Value,<<"revision">> => Rev},
    Body=case kind(Topic) of device -> Base#{<<"subject">> => Subject};_ -> Base end,
    Packet=ba_cose:sign1(<<?DOMAIN/binary,Session/binary>>,ba_cose:fields(to_wire,Body,wire_hex(Topic)),Private),
    true=byte_size(Packet)=<?RECORD_MAX,Packet.

%% {ok, Record} for a valid, signed, live record of this Session; else error.
check(Packet,#{session := Session,invitation := Invitation},Now) ->
    try
        true=is_binary(Packet) andalso byte_size(Packet)=<?RECORD_MAX,
        #{<<"author">> := Claimed}=ba_cose:peek(Packet),
        true=is_binary(Claimed) andalso byte_size(Claimed)=:=32,
        Wire=ba_cose:verify1(<<?DOMAIN/binary,Session/binary>>,Packet,Claimed),
        #{<<"topic">> := Topic}=Wire,
        Addressed=[<<"subject">> || kind(Topic)=:=device],
        ba_json:exact(Wire,[<<"author">>,<<"join">>,<<"topic">>,<<"value">>,<<"revision">>|Addressed]),
        #{<<"author">> := Author,<<"join">> := Join,
          <<"value">> := Value,<<"revision">> := Rev}=Body=ba_cose:fields(from_wire,Wire,wire_hex(Topic)),
        Subject=case Addressed of [] -> subject(Topic,Author,Session);_ -> maps:get(<<"subject">>,Body) end,
        true=ba_authentication:joined(Session,Author,Join,Invitation),
        ok=valid(Author,Subject,Topic,Value,Session),
        Record=#{author => Author,subject => Subject,topic => Topic,value => Value,revision => Rev},
        true=valid_time(Record,Now),
        {ok,Record}
    catch _:_ -> error end.

valid_time(#{topic := Topic,value := Value,revision := Rev},Now) ->
    is_integer(Rev) andalso Rev>0 andalso Rev=<Now+?SKEW_MS andalso alive(Topic,Value,Rev,Now).

subject(Topic,Author,Session) ->
    case kind(Topic) of self -> Author;session -> Session end.
kind(Topic) -> maps:get(subject,topic(Topic)).
wire_hex(Topic) ->
    case kind(Topic) of device -> [{<<"subject">>,64}|?WIRE_HEX];_ -> ?WIRE_HEX end.

valid(Author,Subject,Topic,Value,Session) ->
    true=is_binary(Topic) andalso byte_size(Topic)=<160,
    #{subject := Kind,check := Check}=topic(Topic),
    true=case Kind of self -> Subject=:=Author;session -> Subject=:=Session;
                      device -> ba_hex:valid(Subject,64) andalso Subject=/=Author end,
    ok=Check(Value).

%% ---- Topics ----------------------------------------------------------------------
%% Subject, lifetime, validation, delivery and retention live with each topic.
%% Most topics flow through the river and retain their newest revision.
delivery(Definition) -> maps:get(delivery,Definition,river).
forwarding(#{forwarding := Rule}) -> Rule;
forwarding(Definition) ->
    case delivery(Definition) of river -> always;_ -> until_handled end.
retained(Definition) -> maps:get(retain,Definition,true).

topic(<<"device">>) -> #{subject => self,lifetime => infinity,delivery => neighbour,check => fun device/1};
%% One-shot orderly departure. Accept old builds' true but do not use it.
topic(<<"here">>) -> #{subject => self,lifetime => 10000,delivery => neighbour,retain => false,now_only => true,
    check => fun(B) when is_boolean(B) -> ok end};
%% One Session-scoped subscription, followed by addressed, unretained reports.
topic(<<"monitor_interest">>) ->
    #{subject => self,lifetime => infinity,remember => false,check => fun ba_monitor_stream:valid_interest/1};
%% Block N of a Device's newest Monitor report, on the river: sent only when
%% its connections change, so every Device keeps every Device's last report.
topic(<<"monitor_report:",N/binary>>) when byte_size(N)>0,byte_size(N)=<2 ->
    B=binary_to_integer(N),
    true=B>=0 andalso B<32 andalso N=:=integer_to_binary(B),
    #{subject => self,lifetime => infinity,remember => false,check => fun report_block/1};
topic(<<"playback">>) -> #{subject => self,lifetime => infinity,delivery => neighbour,check => fun playback/1};
topic(<<"publication:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<128 ->
    #{subject => self,lifetime => infinity,check => fun(V) -> publication(Source,V) end};
topic(<<"levels">>) -> #{subject => self,lifetime => 5000,check => fun levels/1};
%% Each request for fresh meters names when it was made, so each is news.
topic(<<"levels_interest">>) -> #{subject => session,lifetime => 5000,check => fun interest/1};
topic(<<"response">>) -> #{subject => session,lifetime => 160000,news => true,check => fun response/1};
%% The privileges this Device holds (PLAN 4d): a promise nobody checks.
topic(<<"privileges">>) -> #{subject => self,lifetime => infinity,check => fun privileges/1};
%% Session settings a grant holder sets: the newest revision from any author stands.
topic(<<"session_name">>) -> #{subject => session,lifetime => infinity,check => fun session_name/1};
topic(<<"response_setting">>) -> #{subject => session,lifetime => infinity,check => fun response_setting/1};
%% This Device would like a privilege, or a Session setting a grant holder
%% writes. A grant holder answers; the wish stands until answered or asked again.
topic(<<"wish:",What/binary>>) ->
    #{subject => self,lifetime => infinity,news => true,forwarding => wish_forwarding(What),check => wish(What)};
%% A grant holder's answer about one Device: held (given) or not (declined or
%% taken back). The Device follows the newest answer from any author.
topic(<<"privilege:",Wire/binary>>) ->
    true=ba_privileges:valid([Wire]),
    #{subject => device,lifetime => infinity,news => true,check => fun privilege_answer/1};
%% A ban holder's word about one Device: banned or not. The newest record from
%% any author stands for the Session; every Device refuses a banned Device's
%% records. Its author keeps it across restarts (remember).
topic(<<"ban">>) -> #{subject => device,lifetime => infinity,remember => true,check => fun ban/1};
%% Playback control of a Device's own system-audio publication, and its result.
topic(<<"playback_step">>) ->
    #{subject => device,lifetime => 30000,news => true,now_only => true,check => fun(V) -> ba_playback_control:validate(V#{<<"kind">> => <<"playback_step">>}) end};
topic(<<"playback_result">>) ->
    #{subject => device,lifetime => 60000,news => true,check => fun(V) -> ba_playback_control:validate(V#{<<"kind">> => <<"playback_result">>}) end};
%% A chat line, for an hour: a Device that joins later sees the last hour.
topic(<<"chat:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    #{subject => session,lifetime => 3600000,check => fun chat/1};
%% A Device's direct path to one neighbour: its ICE credentials and candidates,
%% and the neighbour's agent they answer (ba_direct_path). The newest one stands.
topic(<<"path">>) -> #{subject => device,lifetime => 60000,delivery => setup,check => fun path/1};
topic(<<"neighbour_search:",Search:32/binary>>) ->
    true=ba_hex:valid(Search,32),
    #{subject => self,lifetime => ?SEARCH_MS,delivery => introduction,retain => false,check => fun(true) -> ok end};
topic(<<"neighbour_callback:",Search:32/binary>>) ->
    true=ba_hex:valid(Search,32),
    #{subject => device,lifetime => ?SEARCH_MS,delivery => setup,retain => false,check => fun path/1};
topic(<<"neighbour">>) -> #{subject => device,lifetime => ?NEIGHBOUR_REQUEST_MS,delivery => neighbour,retain => false,check => fun neighbour_value/1};
%% Stream setup, direct between the two Devices (ba_stream_format): a
%% listener's endpoint for one attempt at a publisher's source, and the
%% publisher's answer; null means the listener stopped.
topic(<<"listen:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<128 ->
    #{subject => device,lifetime => infinity,delivery => addressed,retain => false,check => fun ba_stream_format:check_listen/1};
topic(<<"stream:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<128 ->
    #{subject => device,lifetime => infinity,delivery => addressed,retain => false,check => fun ba_stream_format:check_stream/1};
topic(<<"flow:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<128 ->
    #{subject => device,lifetime => 60000,delivery => addressed,retain => false,check => fun ba_stream_format:check_flow/1};
topic(<<"observation:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<128 ->
    #{subject => device,lifetime => 60000,delivery => addressed,retain => false,check => fun ba_stream_format:check_observation/1};
topic(<<"seek:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<128 ->
    #{subject => device,lifetime => 60000,delivery => addressed,retain => false,check => fun ba_stream_format:check_seek/1};
topic(<<"feed:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<128 ->
    #{subject => device,lifetime => 60000,delivery => addressed,retain => false,check => fun ba_stream_format:check_feed/1};
%% Whether a Device's promise on Promise, at the revision named, was kept,
%% addressed to that Device. Bound to a revision, it never misleads later.
topic(<<"kept:",Promise/binary>>) ->
    #{subject := self,lifetime := infinity}=topic(Promise),
    #{subject => device,lifetime => infinity,check => fun kept/1};
%% Bounded session-wide requests and their signed, per-author answers.
topic(<<"collect_request:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    #{subject => session,lifetime => ba_quiescence:max_ms(),now_only => true,check => fun ba_quiescence:valid_request/1};
topic(<<"collect_answer:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    #{subject => session,lifetime => ba_quiescence:max_ms(),now_only => true,check => fun ba_quiescence:valid_answer/1};
topic(<<"collect_answer:",Id:32/binary,":",N/binary>>) when byte_size(N)>0,byte_size(N)=<2 ->
    true=ba_hex:valid(Id,32),Block=binary_to_integer(N),
    true=Block>=0 andalso Block<32 andalso N=:=integer_to_binary(Block),
    #{subject => session,lifetime => ba_quiescence:max_ms(),now_only => true,check => fun ba_quiescence:valid_graph_block/1};
%% A read of one Device's private state (ba_reads), addressed to it.
topic(<<"request:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    #{subject => device,lifetime => 60000,delivery => addressed,now_only => true,check => fun ba_requests:valid/1};
%% One block of an answer to a read (ba_reads): never kept, so its lifetime
%% only bounds how late it may arrive.
topic(<<"answer:",Id:32/binary,":",N/binary>>) when byte_size(N)>0,byte_size(N)=<2 ->
    true=ba_hex:valid(Id,32),true=binary_to_integer(N)<32,
    #{subject => device,lifetime => 60000,delivery => addressed,retain => false,check => fun answer/1}.

ban(#{<<"banned">> := Banned}=V) when map_size(V)=:=1,is_boolean(Banned) -> ok.
neighbour_value(#{<<"join">> := Join,<<"decision">> := Decision}=V) when map_size(V)=:=2 ->
    true=ba_hex:valid(Join,32),
    true=lists:member(Decision,[<<"request">>,<<"accepted">>,<<"full">>]),ok.

answer(#{<<"data">> := Data,<<"more">> := More}=V) when map_size(V)=:=2,is_binary(Data),byte_size(Data)=<760,is_boolean(More) -> ok.
report_block(#{<<"report">> := R,<<"data">> := Data,<<"more">> := More}=V)
        when map_size(V)=:=3,is_integer(R),R>0,is_binary(Data),byte_size(Data)=<760,is_boolean(More) -> ok.
path(#{<<"ufrag">> := U,<<"pwd">> := P,<<"candidates">> := Cs,<<"to">> := To}=V) when map_size(V)=:=4 ->
    [true=is_binary(X) andalso byte_size(X)>0 andalso byte_size(X)=<256 || X <- [U,P]],
    true=To=:=null orelse (is_binary(To) andalso byte_size(To)>0 andalso byte_size(To)=<256),
    true=is_map(Cs) andalso map_size(Cs)=<8,
    maps:foreach(fun(N,C) -> true=byte_size(N)=<2 andalso is_binary(C) andalso byte_size(C)=<256 end,Cs),
    true=lists:sum([byte_size(C) || C <- maps:values(Cs)])=<?PATH_CANDIDATES,ok.

kept(#{<<"kept">> := Kept,<<"revision">> := Rev}=V)
        when map_size(V)=:=2,is_boolean(Kept),is_integer(Rev),Rev>0,Rev=<9007199254740991 -> ok.
device(#{<<"name">> := Name,<<"playback_control">> := Offer,<<"audio_error">> := Error}=V)
        when map_size(V)=:=3,is_binary(Name),byte_size(Name)>0,byte_size(Name)=<256,is_boolean(Error) ->
    true=is_list(unicode:characters_to_list(Name)),
    true=lists:member(Offer,[null,<<"always">>,<<"ask">>]),ok.
playback(#{<<"playing">> := Playing,<<"failed">> := Failed,<<"started">> := Started}=V)
        when map_size(V)=:=3,is_boolean(Playing),is_boolean(Failed),is_boolean(Started),(not Started orelse Playing) -> ok.
publication(Source,#{<<"offer">> := Offer,<<"refresh_levels">> := Refresh}=V) when map_size(V)=:=2,is_boolean(Refresh) ->
    case Offer of
        null when not Refresh -> ok;
        #{<<"source">> := Source,<<"kind">> := <<"catalog.offer">>} -> ba_stream_format:validate(Offer)
    end.
levels(#{<<"levels">> := Levels,<<"sampled_at_ms">> := Time}=V)
        when map_size(V)=:=2,is_integer(Time),Time>0,Time=<9007199254740991,
             is_map(Levels),map_size(Levels)>0,map_size(Levels)=<3 ->
    maps:foreach(fun(Key,#{<<"peak_db">> := Peak,<<"rms_db">> := Rms,<<"meter_age_ms">> := Age}=Level) ->
        true=lists:member(Key,[<<"speaker">>,<<"microphone">>,<<"broadcast">>]),
        true=map_size(Level)=:=3,
        true=is_number(Peak) andalso Peak>= -96 andalso Peak=<48,
        true=is_number(Rms) andalso Rms>= -96 andalso Rms=<Peak,
        true=is_integer(Age) andalso Age>=0 andalso Age=<1000
    end,Levels),ok.
privileges(#{<<"held">> := Held}=V) when map_size(V)=:=1 -> true=ba_privileges:valid(Held),ok.
privilege_answer(#{<<"held">> := Held}=V) when map_size(V)=:=1,is_boolean(Held) -> ok;
privilege_answer(#{<<"held">> := Held,<<"wish_revision">> := Rev}=V)
        when map_size(V)=:=2,is_boolean(Held),is_integer(Rev),Rev>0,Rev=<9007199254740991 -> ok.
session_name(#{<<"name">> := Name}=V) when map_size(V)=:=1,is_binary(Name),byte_size(Name)>0,byte_size(Name)=<128 ->
    true=is_list(unicode:characters_to_list(Name)),ok.
response_setting(#{<<"response_ms">> := Ms,<<"automatic">> := Auto}=V) when map_size(V)=:=2,is_boolean(Auto) ->
    ok=ba_response_time:valid(Ms).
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
chat(#{<<"text">> := Text}=V) when map_size(V)=:=1,is_binary(Text),byte_size(Text)>0,byte_size(Text)=<?CHAT_MAX ->
    true=is_list(unicode:characters_to_list(Text)),ok.
interest(#{<<"requested_ms">> := At}=V) when map_size(V)=:=1,is_integer(At),At>0 -> ok.
response(#{<<"count">> := N,<<"sum_ns">> := Sum}=V) when map_size(V)=:=2,
    is_integer(N),N>0,N=<1000000,is_integer(Sum),Sum>=0,Sum=<9007199254740991 -> ok.
