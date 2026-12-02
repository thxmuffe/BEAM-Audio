%% Session records: settings of one Session that a grant holder writes as gossip
%% records (`session_name`, `response_setting`); the newest revision stands.
%% A Device without grant asks the grant holders it is in contact with. The
%% functions on a state map run inside this Device's Session process
%% (ba_session), which owns the state.
-module(ba_session_records).
-export([rename/1,set_response_time/1,adjust_response_time/1,response_setting/0]).
-export([write/3,name/1,response_setting/1,response_change/2,valid_name/1]).

%% ---- Asked of this Device's Session process ---------------------------------------------
rename(Name) -> gen_server:call(ba_session_scope:ref(ba_session),{rename,Name}).
set_response_time(Selection) ->
    gen_server:call(ba_session_scope:ref(ba_session),{response_time,#{<<"selection">> => Selection}}).
%% Automatic Response time measured a new value (ba_response_time).
adjust_response_time(Ms) ->
    gen_server:cast(ba_session_scope:ref(ba_session),{response_time,#{<<"response_ms">> => Ms}}).
response_setting() -> gen_server:call(ba_session_scope:ref(ba_session),response_setting).

%% ---- Inside the Session process -----------------------------------------------------------
%% A grant holder writes a setting as a Session record. Gossip stores it a
%% moment later, so this Device reads its own latest write until gossip holds
%% that revision or a newer one from anyone.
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
%% {Ms, Automatic, Revision, Ready}, from the newest record.
response_setting(#{state := State}=S) ->
    case setting(<<"response_setting">>,S) of
        {Rev,#{<<"response_ms">> := Ms,<<"automatic">> := Auto}} -> {Ms,Auto,Rev,State=:=authorized};
        undefined -> {ba_response_time:default(),true,0,State=:=authorized}
    end.
%% The setting a request asks for: {Ms, Automatic}, or an error.
response_change(#{<<"selection">> := Selection},S) ->
    {Current,_,_,_} = response_setting(S),
    case ba_privileges:holds(grant,S) orelse ba_privileges:holds(on_air,S) of
        false -> {error,forbidden};
        true ->
            case ba_response_time:valid_selection(Selection) of
                ok when Selection=:= <<"automatic">> -> {Current,true};
                ok -> {Selection,false};
                Error -> Error
            end
    end;
%% Recheck the mode here so an in-flight adjustment cannot unpin it.
response_change(#{<<"response_ms">> := Ms},S) ->
    case response_setting(S) of
        {Current,false,_,_} -> {Current,false};
        _ -> case ba_response_time:valid(Ms) of ok -> {Ms,true};Error -> Error end
    end.
valid_name(Name) -> is_binary(Name) andalso byte_size(Name)>0 andalso byte_size(Name)=<128 andalso is_list(unicode:characters_to_list(Name)).
