%% Signed record format and topic rules. No process or transport state.
-module(ba_gossip_record).
-export([sign/5,check/3,topic/1,priority/2,alive/3,alive/4,valid_time/2,delivery/1,forwarding/1,retained/1]).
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
alive(Topic,#{<<"expires_ms">> := End},Rev,Now) ->
    alive(Topic,Rev,Now) andalso (not deadline(Topic) orelse End>Now andalso End>=Rev andalso End-Rev=<ba_quiescence:max_ms());
alive(Topic,_,Rev,Now) -> alive(Topic,Rev,Now).
deadline(<<"collect_request:",_/binary>>) -> true;
deadline(<<"collect_answer:",_/binary>>) -> true;
deadline(<<"watch_graph:",_/binary>>) -> true;
deadline(_) -> false.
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
%% Local forwarding policy. Never trust a priority supplied on the wire.
priority(<<"chat:",_/binary>>,_) -> 2;
priority(_,_) -> 1.

delivery(Definition) -> maps:get(delivery,Definition,river).
forwarding(#{forwarding := Rule}) -> Rule;
forwarding(Definition) ->
    case delivery(Definition) of river -> always;_ -> until_handled end.
retained(Definition) -> maps:get(retain,Definition,true).

%% One-shot orderly departure. Connected paths establish presence.
topic(<<"here">>) -> #{subject => self,lifetime => 10000,delivery => neighbour,retain => false,now_only => true,
    check => fun(false) -> ok end};
topic(<<"playback">>) -> #{subject => self,lifetime => infinity,delivery => neighbour,check => fun playback/1};
topic(<<"publication:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<128 ->
    #{subject => self,lifetime => infinity,check => fun(V) -> publication(Source,V) end};
%% Each request for fresh meters names when it was made, so each is news.
%% The Automatic writer asks for delay summaries (ba_response_time): each renewal is news.
topic(<<"watch_delay">>) -> #{subject => self,lifetime => 60000,news => true,check => fun(true) -> ok end};
%% What the listeners add up to, as the Automatic writer sees them: a figure for the screen and the ratings.
topic(<<"delays">>) -> #{subject => session,lifetime => 60000,news => true,check => fun delays/1};
topic(<<"response">>) -> #{subject => session,lifetime => 160000,news => true,check => fun response/1};
%% The privileges this Device holds (PLAN 4d): a promise nobody checks.
topic(<<"privileges">>) -> #{subject => self,lifetime => infinity,check => fun privileges/1};
%% Session settings a grant holder sets: the newest revision from any author stands.
topic(<<"session_name">>) -> #{subject => session,lifetime => infinity,check => fun session_name/1};
%% Selecting Automatic again is a fresh calibration, even at the same budget.
topic(<<"response_setting">>) -> #{subject => session,lifetime => infinity,news => true,check => fun response_setting/1};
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
%% How a Device is doing (ba_rating), told to its neighbours only.
topic(<<"rating">>) -> #{subject => self,lifetime => infinity,delivery => neighbour,check => fun rating/1};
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
topic(<<"listen:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<161 ->
    #{subject => device,lifetime => infinity,delivery => addressed,retain => false,check => fun ba_stream_format:check_listen/1};
topic(<<"stream:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<161 ->
    #{subject => device,lifetime => infinity,delivery => addressed,retain => false,check => fun ba_stream_format:check_stream/1};
topic(<<"flow:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<161 ->
    #{subject => device,lifetime => 60000,delivery => addressed,retain => false,check => fun ba_stream_format:check_flow/1};
topic(<<"observation:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<161 ->
    #{subject => device,lifetime => 60000,delivery => addressed,retain => false,check => fun ba_stream_format:check_observation/1};
topic(<<"seek:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<161 ->
    #{subject => device,lifetime => 60000,delivery => addressed,retain => false,check => fun ba_stream_format:check_seek/1};
topic(<<"feed:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<161 ->
    #{subject => device,lifetime => 60000,delivery => addressed,retain => false,check => fun ba_stream_format:check_feed/1};
%% Whether a Device's promise on Promise, at the revision named, was kept,
%% addressed to that Device. Bound to a revision, it never misleads later.
topic(<<"kept:",Promise/binary>>) ->
    #{subject := self,lifetime := infinity}=topic(Promise),
    #{subject => device,lifetime => infinity,check => fun kept/1};
%% Bounded session-wide requests and their signed, per-author answers.
topic(<<"collect_request:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    #{subject => session,lifetime => ba_quiescence:max_ms(),now_only => true,route => true,check => fun ba_quiescence:valid_request/1};
%% A standing request for graph reports (ba_watch); each renewal is a new revision, so it picks the route again.
topic(<<"watch_graph:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    #{subject => self,lifetime => ba_quiescence:max_ms(),news => true,route => true,check => fun ba_watch:valid/1};
topic(<<"collect_answer:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    #{subject => device,lifetime => ba_quiescence:max_ms(),delivery => addressed,retain => false,now_only => true,check => fun ba_quiescence:valid_answer/1};
topic(<<"collect_answer:",Id:32/binary,":",N/binary>>) when byte_size(N)>0,byte_size(N)=<2 ->
    true=ba_hex:valid(Id,32),Block=binary_to_integer(N),
    true=Block>=0 andalso Block<32 andalso N=:=integer_to_binary(Block),
    #{subject => device,lifetime => ba_quiescence:max_ms(),delivery => addressed,retain => false,now_only => true,check => fun ba_quiescence:valid_graph_block/1};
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
