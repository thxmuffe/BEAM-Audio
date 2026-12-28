-module(device_api_tests).
-include_lib("eunit/include/eunit.hrl").

%% The table names each command once, in a known shape.
table_test() ->
    Commands=device_api:commands(),
    Names=[N || {N,_,_,_,_} <- Commands],
    ?assertEqual(length(Names),length(lists:usort(Names))),
    [begin
        ?assert(is_atom(N)),
        ?assert(lists:member(Caller,[window,host,owner])),
        ?assert(lists:member(Kind,[read,action])),
        ?assert(is_binary(What) andalso byte_size(What)>0),
        [?assert(is_binary(P) andalso valid_type(T) andalso lists:member(R,[required,optional]) andalso is_binary(D))
         || {P,T,R,D} <- Params]
     end || {N,Caller,Kind,What,Params} <- Commands].

valid_type({enum,[_|_]=Values}) ->
    Names=device_api:enum_names(Values),
    length(Names)=:=length(lists:usort(Names));
valid_type(Type) -> is_binary(Type).

%% Each caller may send its own commands and those of the callers below it.
callers_test() ->
    Window=device_api:methods(window),Host=device_api:methods(host),Owner=device_api:methods(owner),
    ?assertEqual([],Window--Host),
    ?assertEqual([],Host--Owner),
    ?assert(lists:member(<<"network_changed">>,Host--Window)),
    ?assert(lists:member(<<"record_speaker">>,Owner--Host)).

%% Check each declaration against its own provider. Session tabs are
%% intercepted by swarm_sessions before local command dispatch.
handled_test() ->
    Providers=[device_rights,device_consent|swarm_settings:component(device_apis)],
    [begin
        Names=[N || {N,_,_,_,_} <- Module:commands()],
        ?assertEqual([],Names--handlers(Module,[command]))
    end || Module <- Providers],
    Local=[N || {N,_,_,_,_} <- swarm_device_api:commands()],
    Handled=handlers(swarm_device_api,[command])++[list_sessions,new_session,close_session],
    ?assertEqual([],Local--Handled),
    ?assertEqual([],[join_session,session_devices,send,network_changed,measurements]--Local),
    [?assertNot(lists:member(N,Local)) || N <- [audio_control,readiness,speakers,record_speaker]].

handlers(Module,Functions) ->
    {ok,{_,[{debug_info,{debug_info_v1,erl_abstract_code,_}=Info}]}}=beam_lib:chunks(code:which(Module),[debug_info]),
    {debug_info_v1,Backend,Data}=Info,
    {ok,Forms}=Backend:debug_info(erlang_v1,Module,Data,[]),
    [Name || {function,_,F,2,Clauses} <- Forms,lists:member(F,Functions),
             {clause,_,[{atom,_,Name},_],_,_} <- Clauses].
