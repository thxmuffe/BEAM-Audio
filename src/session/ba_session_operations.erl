%% Session operations run in ba_session, which owns the state.
-module(ba_session_operations).
-export([rename/1,rename/2,name/1,known_name/1,valid_name/1]).

rename(Name) -> gen_server:call(ba_session_scope:ref(ba_session),{rename,Name}).

%% Only a Device holding grant can rename the Session.
rename(Name,#{state := authorized}=S) ->
    case {valid_name(Name),ba_privileges:holds(grant,S)} of
        {false,_} -> {{error,invalid_session_name},S};
        {true,true} -> {ok,ba_session:changed(ba_session_records:write(<<"session_name">>,#{<<"name">> => Name},S))};
        {true,false} -> {{error,forbidden},S}
    end;
rename(_,S) -> {{error,forbidden},S}.

%% The newest name record, else the name last known (or the link's).
name(#{name := Name}=S) ->
    case ba_session_records:setting(<<"session_name">>,S) of {_,#{<<"name">> := N}} -> N;undefined -> Name end.
%% The same, or undefined while only the link's placeholder is known. It is what
%% this Device remembers and shows; it is never written to the Session.
known_name(S) -> case name(S) of <<"Session">> -> undefined;Name -> Name end.
valid_name(Name) -> is_binary(Name) andalso byte_size(Name)>0 andalso byte_size(Name)=<128 andalso is_list(unicode:characters_to_list(Name)).
