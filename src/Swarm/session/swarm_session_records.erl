%% Session records: settings of one Session that a grant holder writes as gossip
%% records such as `session_name`; the newest revision stands.
%% A Device without grant asks the grant holders it is in contact with. The
%% functions on a state map run inside this Device's Session process
%% (swarm_session), which owns the state.
-module(swarm_session_records).
-behaviour(swarm_gossip_owners).
-export([write/3,write_revisioned/3,setting/2,session_name/1]).
-export([gossip_topic/1,gossip_event/1]).

gossip_topic(<<"session_name">>) -> {session_name,setting,infinity,fun session_name/1};
%% Older builds wish for a setting. Passed on, but nobody here acts on it.
gossip_topic(<<"wish:session_name">>) -> {wish,promise,infinity,fun session_name/1};
gossip_topic(_) -> undefined.

gossip_event({delivered,#{topic := <<"wish:",_/binary>>}}) -> ok;
gossip_event({delivered,_}) -> session(gossip_changed);
gossip_event(_) -> ok.
session(Event) -> gen_server:cast(swarm_session_scope:ref(swarm_session),Event).

session_name(#{<<"name">> := Name}=V) when map_size(V)=:=1,is_binary(Name),byte_size(Name)>0,byte_size(Name)=<128 ->
    true=is_list(unicode:characters_to_list(Name)),ok.
%% A grant holder writes a setting as a Session record. Gossip stores it a
%% moment later, so this Device reads its own latest write until gossip holds
%% that revision or a newer one from anyone.
%% The adjustment guard compares exact revisions. Allocate once, including
%% when two selections occur before gossip has processed the first one.
write_revisioned(Topic,Value,#{settings := Settings}=S) ->
    Previous=case setting(Topic,S) of undefined -> 0;{At,_} -> At end,
    Rev=max(erlang:system_time(millisecond),Previous+1),
    swarm_gossip:observe(session,Topic,Value,Rev),
    S#{settings := Settings#{Topic => {Rev,Value}}}.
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
