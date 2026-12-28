%% Session records: settings of one Session that a grant holder writes as gossip
%% records (`session_name`, `response_setting`); the newest revision stands.
%% A Device without grant asks the grant holders it is in contact with. The
%% functions on a state map run inside this Device's Session process
%% (swarm_session), which owns the state.
-module(swarm_session_records).
-behaviour(swarm_gossip_owners).
-export([write/3,setting/2,session_name/1]).
-export([gossip_topic/1,gossip_event/1]).

%% Their gossip records (swarm_gossip_owners), on the lane of what everyone
%% follows. The Session name is set with grant, the Response time also with
%% on_air: the newest revision from any author stands.
gossip_topic(<<"session_name">>) -> {session_name,setting,infinity,fun session_name/1};
%% Selecting Automatic again is a fresh calibration, even at the same budget: news.
gossip_topic(<<"response_setting">>) -> {response_setting,report,infinity,fun response_setting/1};
%% The emergency stop. Separate keys keep a later selective stop from superseding one for all.
gossip_topic(<<"silence:",Target/binary>>) when Target=:= <<"all">>;Target=:= <<"microphones">>;Target=:= <<"broadcasts">> ->
    {silence,alarm,10000,fun(true) -> ok end};
%% Older builds wish for a setting. Passed on, but nobody here acts on it.
gossip_topic(<<"wish:session_name">>) -> {wish,promise,infinity,fun session_name/1};
gossip_topic(<<"wish:response_setting">>) -> {wish,promise,infinity,fun response_wish/1};
gossip_topic(_) -> undefined.

gossip_event({delivered,#{author := Author,topic := <<"silence:",Target/binary>>}}) -> session({silence,Author,Target});
gossip_event({delivered,#{topic := <<"wish:",_/binary>>}}) -> ok;
gossip_event({delivered,_}) -> session(gossip_changed);
gossip_event(_) -> ok.
session(Event) -> gen_server:cast(swarm_session_scope:ref(swarm_session),Event).

session_name(#{<<"name">> := Name}=V) when map_size(V)=:=1,is_binary(Name),byte_size(Name)>0,byte_size(Name)=<128 ->
    true=is_list(unicode:characters_to_list(Name)),ok.
response_setting(#{<<"response_ms">> := Ms,<<"automatic">> := Auto}=V) when map_size(V)=:=2,is_boolean(Auto) ->
    ok=swarm_response_setting:valid(Ms);
response_setting(#{<<"response_ms">> := Ms,<<"automatic">> := Auto,<<"margin">> := Margin}=V) when map_size(V)=:=3,is_boolean(Auto) ->
    ok=swarm_response_setting:valid(Ms),
    ok=swarm_response_setting:valid_margin(Margin).

response_wish(#{<<"selection">> := Choice}=V) when map_size(V)=:=1 -> ok=swarm_response_setting:valid_selection(Choice);
response_wish(#{<<"response_ms">> := Ms}=V) when map_size(V)=:=1 -> ok=swarm_response_setting:valid(Ms).

%% A grant holder writes a setting as a Session record. Gossip stores it a
%% moment later, so this Device reads its own latest write until gossip holds
%% that revision or a newer one from anyone.
%% The adjustment guard compares exact revisions. Allocate once, including
%% when two selections occur before gossip has processed the first one.
write(<<"response_setting">>=Topic,Value,#{settings := Settings}=S) ->
    Previous=case setting(Topic,S) of undefined -> 0;{At,_} -> At end,
    Rev=max(erlang:system_time(millisecond),Previous+1),
    swarm_gossip:observe(session,Topic,Value,Rev),
    S#{settings := Settings#{Topic => {Rev,Value}}};
write(Topic,Value,#{settings := Settings}=S) ->
    swarm_gossip:observe(session,Topic,Value),
    S#{settings := Settings#{Topic => {erlang:system_time(millisecond),Value}}}.
setting(Topic,#{session := Session,settings := Settings}) ->
    case {swarm_gossip:newest(Session,Topic),maps:find(Topic,Settings)} of
        %% Two writes in one millisecond: an equal revision is ours only with our value.
        {#{revision := Rev,value := V},{ok,{At,Mine}}} when Rev>At;Rev=:=At,V=:=Mine -> {Rev,V};
        {_,{ok,Own}} -> Own;
        {#{revision := Rev,value := V},error} -> {Rev,V};
        {undefined,error} -> undefined
    end.
