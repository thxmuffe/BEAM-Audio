-module(ba_gossip_tests).
-include_lib("eunit/include/eunit.hrl").

device() -> {P,K}=crypto:generate_key(eddsa,ed25519),{binary:encode_hex(P),K}.
context() ->
    Session=binary:copy(<<"A">>,32),{Inv,InvKey}=ba_authentication:invitation_key(binary:copy(<<"5">>,32)),
    {Session,InvKey,#{session => Session,invitation => Inv}}.
signer(Session,InvKey,Ctx) ->
    {Id,Key}=device(),{Id,Key,Ctx#{join => ba_authentication:join(Session,Id,InvKey)}}.
now_ms() -> erlang:system_time(millisecond).
k(N) -> ba_gossip:key_id(N).
facts(Name) -> #{<<"name">> => Name,<<"playback_control">> => null,<<"audio_error">> => false}.

%% A process state as init/1 and view/1 leave it, for driving the callbacks.
with_state(F) ->
    {Session,InvKey,Ctx}=context(),
    {Id,Key,C}=signer(Session,InvKey,Ctx),
    Table=ets:new(ba_gossip,[named_table,public,set]),
    %% Reception stands in for every send (no direct path is running).
    Test=self(),
    Receptions=spawn_link(fun Loop() -> receive {'$gen_call',From,{send,To,_,Packet}} -> Test ! {sent,To,Packet},gen_server:reply(From,ok),Loop() end end),
    true=register(ba_reception,Receptions),
    flush(),
    put(envelope,crypto:strong_rand_bytes(32)),put(session,Session),
    try F(#{id => Id,private => Key,context => C,peers => [<<"B">>,<<"C">>],records => #{},pending => #{},heard => #{},
            envelope => get(envelope),
            trickle => ba_trickle:new(250,3000,2,erlang:monotonic_time(millisecond)),timer => undefined,rejected => 0},
          {Session,InvKey,Ctx})
    after unlink(Receptions),exit(Receptions,kill),ets:delete(Table) end.
%% What was sent, opened as the receiving Device opens it.
sent() -> receive {sent,To,Packet} -> {[To],open(base64:decode(Packet))} after 0 -> none end.
seal(Payload) -> ba_cose:encrypt0(get(envelope),<<"beamaudio-gossip/v1:",(get(session))/binary>>,ba_cose:encode(Payload)).
open(Sealed) -> ba_cose:decode(ba_cose:decrypt0(get(envelope),<<"beamaudio-gossip/v1:",(get(session))/binary>>,Sealed)).
%% A new own record is pushed once to each neighbour.
pushed() -> case sent() of {[_],#{<<"kind">> := <<"records">>}}=M -> [M|pushed()];none -> [];Other -> error({unexpected,Other}) end.
flush() -> receive _ -> flush() after 0 -> ok end.
%% A gossip message from a neighbour arrives sealed, as through Reception.
cast({exchange,Peer,Payload},S) ->
    {noreply,Next}=ba_gossip:handle_info({reception_delivery,test,Peer,base64:encode(seal(Payload))},S),Next;
cast(M,S) -> {noreply,Next}=ba_gossip:handle_cast(M,S),Next.

%% ---- Records ----------------------------------------------------------------------
promises_are_about_their_author_and_observations_about_the_session_test() ->
    {Session,InvKey,Ctx}=context(),
    {Id,Key,C}=signer(Session,InvKey,Ctx),
    Now=now_ms(),
    P=ba_gossip:sign(C,Id,Key,{Id,<<"device">>,facts(<<"Phone">>)},Now),
    ?assertMatch({ok,#{author := Id,subject := Id,topic := <<"device">>}},ba_gossip:check(P,Ctx,Now)),
    ?assertError(_,ba_gossip:sign(C,Id,Key,{binary:copy(<<"B">>,64),<<"device">>,facts(<<"Phone">>)},Now)),
    O=ba_gossip:sign(C,Id,Key,{Session,<<"response">>,#{<<"count">> => 2,<<"sum_ns">> => 9}},Now),
    ?assertMatch({ok,#{subject := Session}},ba_gossip:check(O,Ctx,Now)),
    ?assertError(_,ba_gossip:sign(C,Id,Key,{Session,<<"response">>,#{<<"count">> => 0,<<"sum_ns">> => 9}},Now)).

promises_never_expire_and_observations_live_for_their_topic_test() ->
    {Session,InvKey,Ctx}=context(),
    {Id,Key,C}=signer(Session,InvKey,Ctx),
    Years=now_ms()-3*365*24*3600*1000,
    Old=ba_gossip:sign(C,Id,Key,{Id,<<"device">>,facts(<<"Phone">>)},Years),
    ?assertMatch({ok,_},ba_gossip:check(Old,Ctx,now_ms())),
    Batch=ba_gossip:sign(C,Id,Key,{Session,<<"response">>,#{<<"count">> => 1,<<"sum_ns">> => 1}},now_ms()-200000),
    ?assertEqual(error,ba_gossip:check(Batch,Ctx,now_ms())).

%% The invitation is the boundary (PLAN 4d): a record needs a join proof for
%% this Session and its author's signature.
foreign_or_forged_records_are_refused_test() ->
    {Session,InvKey,Ctx}=context(),
    {Id,Key,C}=signer(Session,InvKey,Ctx),
    P=ba_gossip:sign(C,Id,Key,{Id,<<"device">>,facts(<<"Phone">>)},now_ms()),
    {Stranger,StrangerKey}=device(),
    Uninvited=ba_gossip:sign(C#{join := binary:copy(<<"0">>,128)},Stranger,StrangerKey,{Stranger,<<"device">>,facts(<<"Phone">>)},now_ms()),
    ?assertEqual(error,ba_gossip:check(Uninvited,Ctx,now_ms())),
    ?assertEqual(error,ba_gossip:check(P,Ctx#{session := binary:copy(<<"B">>,32)},now_ms())),
    {_,Other}=device(),
    Forged=ba_gossip:sign(C,Id,Other,{Id,<<"device">>,facts(<<"Phone">>)},now_ms()),
    ?assertEqual(error,ba_gossip:check(Forged,Ctx,now_ms())).

%% ---- Promising ----------------------------------------------------------------------
a_promise_is_signed_once_per_change_and_pushed_once_to_each_neighbour_test() ->
    with_state(fun(S,_) ->
        S1=cast({make,self,<<"device">>,facts(<<"Phone">>)},S),
        [#{revision := R1}]=maps:values(maps:get(records,S1)),
        ?assertEqual([[<<"B">>],[<<"C">>]],lists:sort([P || {P,_} <- pushed()])),
        %% The same promise again changes nothing.
        ?assertEqual(S1,cast({make,self,<<"device">>,facts(<<"Phone">>)},S1)),
        ?assertEqual(none,sent()),
        S2=cast({make,self,<<"device">>,facts(<<"Studio">>)},S1),
        [#{revision := R2,value := #{<<"name">> := <<"Studio">>}}]=maps:values(maps:get(records,S2)),
        ?assert(R2>R1),
        ?assertNotEqual(ba_gossip:digest(maps:get(records,S1)),ba_gossip:digest(maps:get(records,S2)))
    end).

%% With a neighbour connected, Reception is not used (owner 2026-11-30):
%% records for a Device without a path go to the connected neighbour to pass
%% on; a digest to it waits. That neighbour passes records on over its own
%% path only.
records_go_through_a_connected_neighbour_not_reception_test() ->
    with_state(fun(S0,_) ->
        Test=self(),
        Agent=spawn_link(fun Loop() -> receive {'$gen_cast',{send_data,D}} -> Test ! {path,D},Loop() end end),
        Paths=ets:new(ba_direct_path,[named_table,public,set]),
        try
            true=ets:insert(Paths,{<<"B">>,Agent}),
            Far=binary:copy(<<"D">>,64),
            S=S0#{peers := [<<"B">>,Far]},
            _=cast({make,Far,<<"request:",(binary:copy(<<"1">>,32))/binary>>,#{<<"kind">> => <<"ended">>}},S),
            Opened=fun() -> receive {path,D} -> open(D) after 1000 -> none end end,
            %% To B over its path; to Far relayed through B; nothing through Reception.
            Sent=[Opened(),Opened()],
            ?assert(lists:any(fun(#{<<"kind">> := K}) -> K=:= <<"records">> end,Sent)),
            ?assertEqual(1,length([M || #{<<"kind">> := <<"relay">>,<<"to">> := To}=M <- Sent,To=:=binary:decode_hex(Far)])),
            ?assertEqual(none,sent()),
            %% A digest to Far (no path) waits while B is connected.
            {noreply,_}=ba_gossip:handle_info({trickle,make_ref()},S#{peers := [Far]}),
            ?assertEqual(none,sent()),
            %% B's side: a relay for Far goes on over B's own path to Far.
            true=ets:insert(Paths,{Far,Agent}),
            Relay=#{<<"kind">> => <<"relay">>,<<"to">> => {bytes,binary:decode_hex(Far)},<<"message">> =>
                #{<<"kind">> => <<"records">>,<<"records">> => #{}}},
            _=cast({exchange,<<"A">>,Relay},S),
            ?assertMatch(#{<<"kind">> := <<"records">>},Opened())
        after unlink(Agent),exit(Agent,kill),ets:delete(Paths) end
    end).

%% A record addressed to a Device that is not a neighbour goes straight to it
%% too (ONE_MESSAGING_PATH 1); one to a neighbour goes once, as any record.
an_addressed_record_goes_straight_to_its_subject_test() ->
    Far=binary:copy(<<"D">>,64),
    ?assertEqual([<<"B">>,Far],ba_gossip:targets([<<"B">>],Far,<<"path">>)),
    ?assertEqual([<<"B">>],ba_gossip:targets([<<"B">>],<<"B">>,<<"path">>)),
    ?assertEqual([<<"B">>],ba_gossip:targets([<<"B">>],Far,<<"device">>)),
    with_state(fun(S,_) ->
        _=cast({make,Far,<<"request:",(binary:copy(<<"1">>,32))/binary>>,#{<<"kind">> => <<"ended">>}},S),
        ?assertEqual([[<<"B">>],[<<"C">>],[Far]],lists:sort([P || {P,_} <- pushed()]))
    end).

%% A direct record (stream setup, answer blocks) goes to its subject alone and
%% is kept by neither side: no neighbour gets it, no digest changes.
a_direct_record_goes_only_to_its_subject_and_is_not_kept_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        Far=binary:copy(<<"D">>,64),
        S1=cast({direct,Far,<<"listen:music">>,null},S),
        [{[Far],#{<<"records">> := Out}}]=pushed(),
        ?assertEqual(maps:get(records,S),maps:get(records,S1)),
        %% Coming in: handed over to its subject, not stored.
        {A,AKey,C}=signer(Session,InvKey,Ctx),
        Packet=ba_gossip:sign(C,A,AKey,{maps:get(id,S),<<"stream:music">>,
            #{<<"attempt">> => binary:copy(<<"A">>,32),<<"refused">> => <<"closed">>}},now_ms()),
        Receiver=self(),true=register(ba_audio_receiver,Receiver),
        try
            S2=cast({exchange,A,#{<<"kind">> => <<"records">>,<<"records">> => #{ba_gossip:key_id({A,maps:get(id,S),<<"stream:music">>}) => Packet}}},S1),
            ?assertEqual(maps:get(records,S1),maps:get(records,S2)),
            receive {stream_setup,A,_,{stream,<<"music">>,#{<<"refused">> := <<"closed">>}}} -> ok
            after 1000 -> error(not_delivered) end,
            ?assertEqual(1,map_size(Out))
        after unregister(ba_audio_receiver) end
    end).

%% A chat line takes part in the digest exchange for a minute; after that it is
%% history, kept but not exchanged again (handed to newcomers instead).
old_chat_leaves_the_digest_exchange_test() ->
    Now=now_ms(),
    R=#{{a,a,<<"chat:1">>} => #{topic => <<"chat:1">>,revision => Now-120000},
        {a,a,<<"chat:2">>} => #{topic => <<"chat:2">>,revision => Now-1000},
        {a,a,<<"device">>} => #{topic => <<"device">>,revision => Now-120000}},
    ?assertEqual(lists:sort([{a,a,<<"chat:2">>},{a,a,<<"device">>}]),lists:sort(maps:keys(ba_gossip:synced(R,Now)))).

%% The history handed over is the newest lines that fit one read; lines
%% handed in are checked as records and kept as history.
history_is_handed_over_as_signed_lines_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {A,AKey,C}=signer(Session,InvKey,Ctx),
        Line=fun(N,At) -> ba_gossip:sign(C,A,AKey,{Session,<<"chat:",(binary:copy(integer_to_binary(N),32))/binary>>,
            #{<<"text">> => <<"hello">>}},At) end,
        Now=now_ms(),
        Chat=self(),true=register(ba_chat,Chat),
        try
            {noreply,S1}=ba_gossip:handle_cast({history,[Line(1,Now-120000),Line(2,Now-90000),<<"junk">>]},S),
            ?assertEqual(2,map_size(maps:get(records,S1))),
            [receive {chat_line,A,_,<<"hello">>,_} -> ok after 1000 -> error(not_shown) end || _ <- [1,2]],
            %% Old lines are history: the digest is the empty one.
            ?assertEqual(ba_gossip:digest(#{}),ba_gossip:digest(ba_gossip:synced(maps:get(records,S1),Now))),
            {reply,{ok,Handed},_}=ba_gossip:handle_call(history,self(),S1),
            ?assertEqual([Line(2,Now-90000),Line(1,Now-120000)],Handed)
        after unregister(ba_chat) end
    end).

%% ---- Kept promises -------------------------------------------------------------------
not_kept_decides_with_time_about_the_current_revision_test() ->
    Now=1000000,Old=Now-45000,
    Kept=fun(K,Rev,At) -> #{author => <<"x">>,revision => At,value => #{<<"kept">> => K,<<"revision">> => Rev}} end,
    ?assert(ba_gossip:lapsed(5,[Kept(false,5,Old)],Now)),
    ?assertNot(ba_gossip:lapsed(5,[Kept(false,5,Old+1)],Now)),
    %% The author's newer revision cancels it.
    ?assertNot(ba_gossip:lapsed(6,[Kept(false,5,Old)],Now)),
    %% A newer "kept" cancels it; an older one does not.
    ?assertNot(ba_gossip:lapsed(5,[Kept(false,5,Old),Kept(true,5,Old+1)],Now)),
    ?assert(ba_gossip:lapsed(5,[Kept(true,5,Old-1),Kept(false,5,Old)],Now)),
    ?assertNot(ba_gossip:lapsed(5,[],Now)).

only_promises_can_be_observed_as_kept_test() ->
    {Session,InvKey,Ctx}=context(),
    {Id,Key,C}=signer(Session,InvKey,Ctx),
    Other=binary:copy(<<"B">>,64),V=#{<<"kept">> => false,<<"revision">> => 1},
    ?assertMatch({ok,#{subject := Other}},ba_gossip:check(
        ba_gossip:sign(C,Id,Key,{Other,<<"kept:publication:microphone">>,V},now_ms()),Ctx,now_ms())),
    [?assertError(_,ba_gossip:sign(C,Id,Key,{Other,T,V},now_ms()))
        || T <- [<<"kept:response">>,<<"kept:chat:",(binary:copy(<<"1">>,32))/binary>>,<<"kept:kept:device">>,<<"kept:unknown">>]].

renewing_a_promise_answers_not_kept_about_its_current_revision_test() ->
    with_state(fun(S,_) ->
        #{id := Id}=S,
        Topic= <<"publication:microphone">>,Value=#{<<"offer">> => null,<<"refresh_levels">> => false},
        S1=cast({make,self,Topic,Value},S),_=pushed(),
        #{revision := R1}=maps:get({Id,Id,Topic},maps:get(records,S1)),
        %% About an older revision: answered already.
        ?assertEqual(S1,cast({renew,Topic,R1-1},S1)),
        S2=cast({renew,Topic,R1},S1),
        #{revision := R2,value := Value}=maps:get({Id,Id,Topic},maps:get(records,S2)),
        ?assert(R2>R1),
        ?assertEqual(2,length(pushed()))
    end).

not_kept_is_kept_by_every_device_and_reaches_only_the_keeper_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        #{id := Id}=S,
        {Observer,Key,C}=signer(Session,InvKey,Ctx),
        NotKept=fun(Subject) ->
            ba_gossip:sign(C,Observer,Key,{Subject,<<"kept:publication:microphone">>,#{<<"kept">> => false,<<"revision">> => 7}},now_ms())
        end,
        true=register(ba_audio_receiver,self()),
        try
            _=cast({exchange,<<"B">>,#{<<"kind">> => <<"records">>,<<"records">> => #{k(1) => NotKept(Id)}}},S),
            receive {not_kept,<<"microphone">>,7} -> ok after 1000 -> error(keeper_not_told) end,
            Other=binary:copy(<<"B">>,64),
            _=cast({exchange,<<"B">>,#{<<"kind">> => <<"records">>,<<"records">> => #{k(2) => NotKept(Other)}}},S),
            ?assertMatch([#{author := Observer,value := #{<<"kept">> := false}}],
                ba_gossip:about(Other,<<"kept:publication:microphone">>)),
            receive {not_kept,_,_}=M -> error({unexpected,M}) after 50 -> ok end
        after unregister(ba_audio_receiver) end
    end).

%% Both locally signed and incoming observations wake audio, including a
%% positive observation (which cancels a pending lapse).
audio_observations_are_visible_to_receivers_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Publisher,Key,C}=signer(Session,InvKey,Ctx),Topic= <<"publication:music">>,
        Observation= <<"kept:",Topic/binary>>,Rev=now_ms()-50000,
        Push=fun(Author,Subject,T,Packet,Before) ->
            cast({exchange,<<"B">>,#{<<"kind">> => <<"records">>,
                <<"records">> => #{k({Author,Subject,T}) => Packet}}},Before)
        end,
        Promise=ba_gossip:sign(C,Publisher,Key,{Publisher,Topic,#{<<"offer">> => null,<<"refresh_levels">> => false}},Rev),
        Promised=Push(Publisher,Publisher,Topic,Promise,S),
        true=register(ba_audio_receiver,self()),
        try
            _=cast(audio_publications,Promised),
            receive {publication,Publisher,#{<<"revision">> := Rev}} -> ok after 1000 -> error(no_replay) end,
            Seen=cast({make,Publisher,Observation,#{<<"kept">> => false,<<"revision">> => Rev}},Promised),
            receive {publication_observed,Publisher,<<"music">>} -> ok after 1000 -> error(no_local_event) end,
            ?assert(is_integer(ba_gossip:lapse_delay(Publisher,Topic,Rev))),
            {Observer,ObserverKey,OC}=signer(Session,InvKey,Ctx),
            #{revision := ObservedAt}=maps:get({maps:get(id,S),Publisher,Observation},maps:get(records,Seen)),
            Kept=ba_gossip:sign(OC,Observer,ObserverKey,{Publisher,Observation,
                #{<<"kept">> => true,<<"revision">> => Rev}},ObservedAt+1),
            _=Push(Observer,Publisher,Observation,Kept,Seen),
            receive {publication_observed,Publisher,<<"music">>} -> ok after 1000 -> error(no_remote_event) end,
            ?assertEqual(undefined,ba_gossip:lapse_delay(Publisher,Topic,Rev))
        after unregister(ba_audio_receiver) end
    end).

%% ---- Exchange -----------------------------------------------------------------------
a_matching_digest_counts_toward_skipping_the_next_send_test() ->
    with_state(fun(S,_) ->
        S1=cast({exchange,<<"B">>,#{<<"kind">> => <<"digest">>,<<"digest">> => ba_gossip:digest(#{})}},S),
        ?assertEqual(1,maps:get(c,maps:get(trickle,S1))),
        ?assertEqual(none,sent())
    end).

a_different_digest_gets_a_summary_and_restarts_the_timer_test() ->
    with_state(fun(S,_) ->
        S1=cast({make,self,<<"device">>,facts(<<"Phone">>)},S),_=pushed(),
        _=cast({exchange,<<"B">>,#{<<"kind">> => <<"digest">>,<<"digest">> => ba_gossip:digest(#{})}},S1),
        {[<<"B">>],#{<<"kind">> := <<"summary">>,<<"entries">> := Entries}}=sent(),
        ?assertEqual(1,map_size(Entries)),
        ?assertEqual(none,sent())
    end).

a_split_summary_repairs_records_between_pages_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Id,Key,C}=signer(Session,InvKey,Ctx),Now=now_ms(),
        Keys=lists:sort([{k(K),K} || N <- lists:seq(1,61),
            K <- [{Id,Session,<<"chat:",(binary:encode_hex(<<N:128>>))/binary>>}]]),
        Mine=[K || {I,K} <- lists:enumerate(Keys),I rem 2=:=1],
        Gaps=Keys--Mine,
        Value=#{<<"text">> => <<"hello">>},
        Missing=maps:from_list([{K,#{topic => Topic,revision => Now,
            packet => ba_gossip:sign(C,Id,Key,{Session,Topic,Value},Now)}}
            || {_,K={_,_,Topic}} <- Gaps]),
        Have=maps:from_list([{K,#{topic => Topic,revision => Now}} || {_,K={_,_,Topic}} <- Mine]),
        Ready=S#{heard := #{<<"B">> => true}},
        _=cast({exchange,<<"B">>,#{<<"kind">> => <<"digest">>,<<"digest">> => ba_gossip:digest(#{})}},
            Ready#{records := Have}),
        Pages=summary_pages(),
        ?assert(length(Pages)>1),
        [cast({exchange,<<"B">>,Page},Ready#{records := Missing}) || Page <- Pages],
        Repaired=[Entry || {_,#{<<"records">> := Records}} <- pushed(),Entry <- maps:to_list(Records)],
        ?assertEqual(lists:sort([{k(K),Packet} || {K,#{packet := Packet}} <- maps:to_list(Missing)]),
            lists:sort(Repaired)),
        [?assert(byte_size(seal(Page))=<1200) || Page <- Pages],
        ?assertEqual(none,sent())
    end).

summary_pages() ->
    case sent() of
        {[<<"B">>],#{<<"kind">> := <<"summary">>}=Page} -> [Page|summary_pages()];
        none -> []
    end.

a_summary_gets_what_the_peer_lacks_and_never_a_summary_back_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        S1=cast({make,self,<<"device">>,facts(<<"Phone">>)},S),_=pushed(),
        %% The peer holds nothing: it gets this Device's record, nothing more.
        _=cast({exchange,<<"B">>,summary(#{})},S1),
        {[<<"B">>],#{<<"kind">> := <<"records">>,<<"records">> := One}}=sent(),
        ?assertEqual(1,map_size(One)),
        ?assertEqual(none,sent()),
        %% The peer holds a record this Device lacks: it gets this Device's summary.
        {Other,OKey,OC}=signer(Session,InvKey,Ctx),
        Key={Other,Other,<<"device">>},
        _=OC,_=OKey,
        Entries=maps:from_list([{ba_gossip:key_id(K),1} || K <- [Key]]),
        Late=S1#{trickle := (maps:get(trickle,S1))#{i := 3000}},
        Asked=cast({exchange,<<"B">>,summary(Entries)},Late),
        {[<<"B">>],#{<<"kind">> := <<"records">>}}=sent(),
        %% Not answered with a summary (no loop): the timer restarts, so this
        %% Device's next digest comes soon and brings the peer's summary.
        ?assertEqual(none,sent()),
        ?assertEqual(250,maps:get(i,maps:get(trickle,Asked))),
        %% A part of a summary covers its own key range only.
        Ranged=cast({exchange,<<"B">>,#{<<"kind">> => <<"summary">>,<<"entries">> => #{},
            <<"from">> => binary:copy(<<"F">>,32),<<"to">> => binary:copy(<<"F">>,32)}},S1),
        ?assertEqual(none,sent()),_=Ranged
    end).

summary(Entries) -> #{<<"kind">> => <<"summary">>,<<"entries">> => Entries,
    <<"from">> => binary:copy(<<"0">>,32),<<"to">> => binary:copy(<<"F">>,32)}.

newer_records_are_kept_older_ignored_and_nothing_is_forwarded_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Other,OKey,OC}=signer(Session,InvKey,Ctx),
        Now=now_ms(),
        Old=ba_gossip:sign(OC,Other,OKey,{Other,<<"device">>,facts(<<"Old">>)},Now-10),
        New=ba_gossip:sign(OC,Other,OKey,{Other,<<"device">>,facts(<<"New">>)},Now),
        S1=cast({exchange,<<"B">>,#{<<"kind">> => <<"records">>,<<"records">> => #{k(1) => New}}},S),
        ?assertMatch(#{Other := #{<<"name">> := <<"New">>}},ba_gossip:values(<<"device">>)),
        ?assertEqual(maps:get(records,S1),maps:get(records,cast({exchange,<<"C">>,#{<<"kind">> => <<"records">>,<<"records">> => #{k(1) => Old,k(2) => New}}},S1))),
        receive {'$gen_cast',{session_request,_,_}}=M -> ?assertEqual(not_forwarded,M) after 0 -> ok end
    end).

%% After a restart this Device holds nothing; a neighbour still holds what it
%% said before. It takes its own records back like any other, so both hold
%% the same and their digests agree: gossip goes quiet instead of repairing
%% the same difference forever.
own_records_back_after_a_restart_are_kept_so_digests_agree_test() ->
    with_state(fun(S,_) ->
        #{id := Id,private := Key,context := C}=S,
        Topic= <<"chat:",(binary:copy(<<"1">>,32))/binary>>,
        Line=ba_gossip:sign(C,Id,Key,{maps:get(session,C),Topic,#{<<"text">> => <<"before restart">>}},now_ms()-1000),
        {ok,Neighbour}=ba_gossip:check(Line,C,now_ms()),
        Held=#{{Id,maps:get(subject,Neighbour),maps:get(topic,Neighbour)} => Neighbour#{packet => Line}},
        S1=cast({exchange,<<"B">>,#{<<"kind">> => <<"records">>,<<"records">> => #{k(1) => Line}}},S),
        ?assertEqual(ba_gossip:digest(Held),ba_gossip:digest(maps:get(records,S1))),
        %% Not acted on again: its own chat line does not come back as news.
        receive {chat_line,_,_,_,_}=M -> ?assertEqual(not_delivered,M) after 0 -> ok end,
        %% Its next promise on that topic still supersedes the returned one.
        S2=cast({make,session,Topic,#{<<"text">> => <<"edited">>}},S1),
        ?assertMatch([#{value := #{<<"text">> := <<"edited">>}}],maps:values(maps:get(records,S2)))
    end).

expired_observations_leave_the_store_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        {Other,OKey,OC}=signer(Session,InvKey,Ctx),
        Batch=ba_gossip:sign(OC,Other,OKey,{Session,<<"levels_interest">>,#{<<"requested_ms">> => 1}},now_ms()-4900),
        S1=cast({exchange,<<"B">>,#{<<"kind">> => <<"records">>,<<"records">> => #{k(1) => Batch}}},S),
        ?assertEqual(1,map_size(maps:get(records,S1))),
        timer:sleep(150),
        S2=cast({exchange,<<"B">>,summary(#{})},S1),
        ?assertEqual(#{},maps:get(records,S2)),
        ?assertEqual(#{},ba_gossip:values(<<"levels_interest">>))
    end).

%% A promise made before the Session is known is made once the view arrives.
promises_wait_for_the_session_test() ->
    with_state(fun(S,_) ->
        Early=cast({make,self,<<"device">>,facts(<<"Phone">>)},S#{context := undefined}),
        ?assertEqual(#{},maps:get(records,Early)),
        #{context := #{session := Session,invitation := Inv,join := Join}}=S,
        Ready=cast({view,#{session => Session,invitation => Inv,join => Join,neighbours => [],envelope => get(envelope)}},Early),
        ?assertMatch([#{value := #{<<"name">> := <<"Phone">>}}],maps:values(maps:get(records,Ready)))
    end).

%% A request travels as a record addressed to one Device: its subject is sent,
%% it is never the author, and only request kinds are accepted.
addressed_requests_carry_their_subject_test() ->
    {Session,InvKey,Ctx}=context(),
    {Id,Key,C}=signer(Session,InvKey,Ctx),
    Target=binary:copy(<<"B">>,64),Topic= <<"request:",(binary:copy(<<"C">>,32))/binary>>,
    Ended=#{<<"kind">> => <<"ended">>},
    P=ba_gossip:sign(C,Id,Key,{Target,Topic,Ended},now_ms()),
    ?assertMatch({ok,#{author := Id,subject := Target,value := Ended}},ba_gossip:check(P,Ctx,now_ms())),
    ?assertError(_,ba_gossip:sign(C,Id,Key,{Id,Topic,Ended},now_ms())),
    ?assertError(_,ba_gossip:sign(C,Id,Key,{Target,Topic,#{<<"kind">> => <<"digest">>,<<"digest">> => binary:copy(<<"D">>,32)}},now_ms())),
    %% Requests live a minute.
    Old=ba_gossip:sign(C,Id,Key,{Target,Topic,Ended},now_ms()-61000),
    ?assertEqual(error,ba_gossip:check(Old,Ctx,now_ms())).

%% A request is for the Device as it runs now. One signed before this Session
%% runtime started (the End that removed it, before it rejoined) is kept and
%% passed on, but not executed again.
requests_from_before_this_runtime_are_not_executed_again_test() ->
    with_state(fun(S0,{Session,InvKey,Ctx}) ->
        #{id := Id}=S0,Started=now_ms(),S=S0#{started => Started},
        {Other,OKey,OC}=signer(Session,InvKey,Ctx),
        Test=self(),
        Membership=spawn(fun Loop() -> receive
            {'$gen_call',From,current} ->
                gen_server:reply(From,{ok,#{policy => #{members => #{Other => []},defaults => []}}}),Loop();
            {'$gen_cast',{session_request,Peer,Payload}} -> Test ! {executed,Peer,Payload},Loop()
        end end),
        true=register(ba_session,Membership),
        try
            Ended=#{<<"kind">> => <<"ended">>},
            Request=fun(N,Rev) -> ba_gossip:sign(OC,Other,OKey,{Id,<<"request:",(binary:copy(N,32))/binary>>,Ended},Rev) end,
            S1=cast({exchange,<<"B">>,#{<<"kind">> => <<"records">>,<<"records">> => #{k(1) => Request(<<"1">>,Started-2000)}}},S),
            ?assertEqual(1,map_size(maps:get(records,S1))),
            receive {executed,_,_}=Stale -> ?assertEqual(not_executed,Stale) after 100 -> ok end,
            _=cast({exchange,<<"B">>,#{<<"kind">> => <<"records">>,<<"records">> => #{k(2) => Request(<<"2">>,Started+10)}}},S1),
            receive {executed,Other,Ended} -> ok after 1000 -> error(new_request_not_executed) end
        after unregister(ba_session),exit(Membership,kill) end
    end).

%% A Session's orderly end (Leave, quit): promises still queued when the
%% supervisor stops this process are signed and sent first, such as the
%% audio receiver's off air for each source.
queued_promises_leave_before_an_orderly_stop_test() ->
    OldSeed=os:getenv("BA_IDENTITY_SEED"),os:putenv("BA_IDENTITY_SEED",lists:duplicate(64,$E)),
    {Pub,_}=ba_authentication:identity(),Id=binary:encode_hex(Pub),
    {Session,InvKey,Ctx}=context(),Peer=binary:copy(<<"B">>,64),Envelope=crypto:strong_rand_bytes(32),
    View=(Ctx#{join => ba_authentication:join(Session,Id,InvKey)})#{envelope => Envelope,neighbours => [Peer]},
    Test=self(),
    Membership=spawn(fun Loop() -> receive {'$gen_call',From,current} -> gen_server:reply(From,{ok,View}),Loop();_ -> Loop() end end),
    Receptions=spawn(fun Loop() -> receive {'$gen_call',From,{send,_,_,Packet}} -> Test ! {sent,Packet},gen_server:reply(From,ok),Loop() end end),
    true=register(ba_session,Membership),true=register(ba_reception,Receptions),
    Trap=process_flag(trap_exit,true),
    try
        {ok,Gossip}=gen_server:start_link({local,ba_gossip},ba_gossip,[],[]),
        Topics=[<<"publication:source-",(integer_to_binary(N))/binary>> || N <- lists:seq(1,100)],
        [gossip_cast(Gossip,{make,self,T,#{<<"offer">> => null,<<"refresh_levels">> => false}}) || T <- Topics],
        exit(Gossip,shutdown),
        receive {'EXIT',Gossip,shutdown} -> ok after 5000 -> error(gossip_did_not_stop) end,
        put(envelope,Envelope),put(session,Session),
        Sent=lists:usort([T || #{<<"kind">> := <<"records">>,<<"records">> := R} <- sent_all(),
            P <- maps:values(R),{ok,#{topic := T}} <- [ba_gossip:check(P,View,now_ms())]]),
        ?assertEqual(lists:sort(Topics),Sent)
    after
        process_flag(trap_exit,Trap),
        unregister(ba_session),unregister(ba_reception),[exit(P,kill) || P <- [Membership,Receptions]],
        case OldSeed of false -> os:unsetenv("BA_IDENTITY_SEED");_ -> os:putenv("BA_IDENTITY_SEED",OldSeed) end
    end.
gossip_cast(Pid,Message) -> gen_server:cast(Pid,Message).
sent_all() -> receive {sent,Packet} -> [open(base64:decode(Packet))|sent_all()] after 0 -> [] end.

%% Last words: a stopping Device's own recent records go once more through
%% Reception, since it cannot repair a datagram lost on a direct path later.
last_words_repeat_recent_own_records_through_reception_test() ->
    with_state(fun(S,{Session,InvKey,Ctx}) ->
        #{id := Id,private := Key,context := C}=S,
        S1=cast({make,self,<<"publication:mic">>,#{<<"offer">> => null,<<"refresh_levels">> => false}},S),
        _=pushed(),
        Old=ba_gossip:sign(C,Id,Key,{Id,<<"device">>,facts(<<"Long ago">>)},now_ms()-60000),
        {Other,OKey,OC}=signer(Session,InvKey,Ctx),
        Theirs=ba_gossip:sign(OC,Other,OKey,{Other,<<"device">>,facts(<<"Theirs">>)},now_ms()),
        S2=cast({exchange,<<"B">>,#{<<"kind">> => <<"records">>,<<"records">> => #{k(1) => Old,k(2) => Theirs}}},S1),
        ok=ba_gossip:terminate(shutdown,S2),
        Sent=pushed(),
        ?assertEqual([[<<"B">>],[<<"C">>]],lists:sort([P || {P,_} <- Sent])),
        Topics=lists:usort([T || {_,#{<<"records">> := R}} <- Sent,P <- maps:values(R),{ok,#{topic := T}} <- [ba_gossip:check(P,C,now_ms())]]),
        ?assertEqual([<<"publication:mic">>],Topics)
    end).
