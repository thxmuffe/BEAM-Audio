%% The delay in force in one Session: how much earlier this Device plays there,
%% beside the hardware's own correction. It is kept with the Session's
%% invitation ID, because a tab ID can change on rejoin. What a calibration
%% round measured is not its concern: anything that knows the delay sets it.
-module(ba_session_alignment).
-behaviour(gen_server).
-export([start_link/0,set/2,ms/0,settings/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
%% Until 2026-12-25 the delay was saved among a round's results. Reading that
%% record needs its atoms, and the module that wrote it may not be loaded yet.
-define(OLD_ATOMS,[session,device,role,position,alignment,alignment_round,measurement,map,heard,failed,
                   round,pairs,slot,detected,output_device,output_channel,onboard,bluetooth,arrival_ms,ir_snr_db,
                   reference_input,input_channel,level_db,volumes,clock_ms]).

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).

%% Ms is all that this Device should correct by; what the hardware correction
%% already does is subtracted here, once. Round tells where it came from.
%% Returns what was corrected before.
-spec set(number(),binary()) -> number().
set(Ms,Round) -> gen_server:call(ba_session_scope:ref(?MODULE),{set,Ms,Round}).

ms() -> ba_published_state:get(?MODULE,[ms],0).
settings() ->
    Hardware=ba_audio_engine:output_correction_ms(),
    Relative=ms(),
    #{ms => Hardware+Relative,hardware_ms => Hardware,alignment_ms => Relative,
      round => ba_published_state:get(?MODULE,[round],null)}.

init([]) ->
    _=ba_published_state:open(?MODULE),
    S=case ba_session:published_status() of
        #{session := Session,id := Self} -> load(Session,Self);
        _ -> #{ms => 0,round => null}
    end,
    activate(S),
    {ok,S}.

handle_call({set,Ms,Round},_,S) ->
    #{ms := Before,hardware_ms := Hardware}=settings(),
    Next=S#{ms := Ms-Hardware,round := Round},
    _=save(Next),
    activate(Next),
    {reply,Before,Next};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(_,S) -> {noreply,S}.
handle_info(_,S) -> {noreply,S}.

load(Session,Self) ->
    Empty=#{session => Session,device => Self,ms => 0,round => null},
    case ba_saved_sessions:load_profile(Session,session_alignment) of
        #{session := Session,device := Self,ms := _,round := _}=Saved -> Saved;
        _ ->
            true=lists:all(fun is_atom/1,?OLD_ATOMS),
            case ba_saved_sessions:load_profile(Session,session_audio) of
                #{session := Session,device := Self,alignment := Ms}=Old ->
                    Moved=Empty#{ms := Ms,round := old_round(Old)},
                    _=save(Moved),
                    Moved;
                _ -> Empty
            end
    end.
%% Before it was saved by itself, the round was the latest one.
old_round(#{alignment_round := Id}) -> Id;
old_round(#{measurement := #{round := Id}}) -> Id;
old_round(_) -> null.

save(#{session := Session}=S) -> ba_saved_sessions:save_profile(Session,session_alignment,S);
save(_) -> ok.

activate(#{ms := Ms,round := Round}) ->
    ok=ba_published_state:publish(?MODULE,#{ms => Ms,round => Round}),
    case ba_session_scope:whereis(ba_audio_engine) of
        undefined -> ok;
        Pid -> gen_server:cast(Pid,{session_alignment,Ms})
    end.
