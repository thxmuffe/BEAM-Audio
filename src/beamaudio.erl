%% Starts the Device runtime: the ba_device application, a non-distributed VM.
%% Launchers put ba_device and its dependencies on the code path.
-module(beamaudio).
-export([start/0, start/1, start_clean/1]).

start() ->
    case application:ensure_all_started(ba_device) of
        {ok,_}=Started -> extensions(),Started;
        Error -> Error
    end.

%% Applications a product adds beside this one, such as a calibration provider
%% (docs/protocols/calibration.md): their names in BA_EXTENSIONS, separated by
%% commas, on the code path. The Device runs without one that cannot start.
extensions() ->
    [case application:ensure_all_started(list_to_atom(Name)) of
         {ok,_} -> ok;
         {error,Reason} -> logger:error("Extension ~ts did not start: ~p",[Name,Reason])
     end || Name <- string:lexemes(os:getenv("BA_EXTENSIONS","")," ,")],
    ok.

%% A test owns this fresh directory. Leave the normal Device's files alone.
start_clean(Directory) ->
    case whereis(ba_device_sup) of
        undefined ->
            case file:make_dir(Directory) of
                ok ->
                    ok=file:change_mode(Directory,8#700),
                    {ok,_}=application:ensure_all_started(crypto),
                    Seed=binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(32))),
                    true=os:putenv("BA_STATE_DIR",filename:absname(Directory)),
                    true=os:putenv("BA_IDENTITY_SEED",Seed),
                    start();
                Error -> Error
            end;
        _ -> {error,device_already_started}
    end.

%% Start the same Device as the apps, with optional local consent overrides
%% and a create/join request. Session discovery runs in the Device's workers.
start(Options) ->
    case start() of
        {ok,_} ->
            ok=apply_consent(maps:get(consent,Options,#{})),
            {ok,start_session(maps:get(session,Options,undefined))};
        Error -> Error
    end.

apply_consent(Consent) when map_size(Consent)=:=0 -> ok;
apply_consent(Consent) -> ba_device_config:change(Consent,#{}).

start_session(undefined) -> #{};
start_session(#{<<"method">> := Method}=Command)
        when Method=:= <<"create_session">>;Method=:= <<"join_session">> ->
    ba_sessions:request(Command).
