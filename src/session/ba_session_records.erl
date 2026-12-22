%% Session records: settings of one Session that a grant holder writes as gossip
%% records (`session_name`, `response_setting`); the newest revision stands.
%% A Device without grant asks the grant holders it is in contact with. The
%% functions on a state map run inside this Device's Session process
%% (ba_session), which owns the state.
-module(ba_session_records).
-export([rename/1,write/3,setting/2,name/1,valid_name/1]).

rename(Name) -> gen_server:call(ba_session_scope:ref(ba_session),{rename,Name}).

%% ---- Inside the Session process -----------------------------------------------------------
%% A grant holder writes a setting as a Session record. Gossip stores it a
%% moment later, so this Device reads its own latest write until gossip holds
%% that revision or a newer one from anyone.
%% The adjustment guard compares exact revisions. Allocate once, including
%% when two selections occur before gossip has processed the first one.
write(<<"response_setting">>=Topic,Value,#{settings := Settings}=S) ->
    Previous=case setting(Topic,S) of undefined -> 0;{At,_} -> At end,
    Rev=max(erlang:system_time(millisecond),Previous+1),
    ba_gossip:observe(session,Topic,Value,Rev),
    S#{settings := Settings#{Topic => {Rev,Value}}};
write(Topic,Value,#{settings := Settings}=S) ->
    ba_gossip:observe(session,Topic,Value),
    S#{settings := Settings#{Topic => {erlang:system_time(millisecond),Value}}}.
setting(Topic,#{session := Session,settings := Settings}) ->
    case {ba_gossip:newest(Session,Topic),maps:find(Topic,Settings)} of
        %% Two writes in one millisecond: an equal revision is ours only with our value.
        {#{revision := Rev,value := V},{ok,{At,Mine}}} when Rev>At;Rev=:=At,V=:=Mine -> {Rev,V};
        {_,{ok,Own}} -> Own;
        {#{revision := Rev,value := V},error} -> {Rev,V};
        {undefined,error} -> undefined
    end.
%% The newest name record, else the name last known (or the link's).
name(#{name := Name}=S) ->
    case setting(<<"session_name">>,S) of {_,#{<<"name">> := N}} -> N;undefined -> Name end.
valid_name(Name) -> is_binary(Name) andalso byte_size(Name)>0 andalso byte_size(Name)=<128 andalso is_list(unicode:characters_to_list(Name)).
