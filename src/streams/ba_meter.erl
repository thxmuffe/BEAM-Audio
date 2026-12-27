%% A level meter as this Device shows and reports it: the signal, which counts
%% for a second after it was measured, and the output's volume knob, which
%% counts until it changes.
-module(ba_meter).
-export([from_level/3,age/2,fresh/1,stage/1,signal_fields/0,reported/1]).
-define(FRESH_MS,1000).
-define(KNOB,[<<"volume_pct">>,<<"volume_cdb">>,<<"muted">>]).

fresh(AgeMs) -> AgeMs>=0 andalso AgeMs=<?FRESH_MS.

%% From the engine's level of this signal, measured ElapsedMs before now
%% besides its own age. Empty when nothing is known.
from_level(Key,Level,ElapsedMs) ->
    Knob=maps:with(?KNOB,maps:from_list([{atom_to_binary(K),V} || {K,V} <- maps:to_list(Level)])),
    Output=case {Key,Level} of
        {speaker,#{output := #{name := Name}}} when is_binary(Name),byte_size(Name)>0,byte_size(Name)=<256 ->
            Knob#{<<"output_name">> => Name};
        _ -> Knob
    end,
    case Level of
        #{peak_db := Peak,rms_db := Rms,meter_age_ms := Age} ->
            age(Output#{<<"peak_db">> => Peak,<<"rms_db">> => Rms,<<"meter_age_ms">> => Age,
                        <<"meter_stage">> => stage(atom_to_binary(Key))},ElapsedMs);
        _ -> Output
    end.

%% The meter ElapsedMs later: without its signal once that is too old.
age(#{<<"meter_age_ms">> := Age}=Meter,ElapsedMs) ->
    case fresh(Age+ElapsedMs) of
        true -> Meter#{<<"meter_age_ms">> := Age+ElapsedMs};
        false -> knob(Meter)
    end;
age(Meter,_) -> knob(Meter).
knob(Meter) -> maps:with([<<"output_name">>|?KNOB],Meter).

%% Where the signal is measured.
stage(<<"speaker">>) -> <<"output_submitted">>;
stage(_) -> <<"capture">>.

signal_fields() -> [<<"peak_db">>,<<"rms_db">>,<<"meter_age_ms">>,<<"meter_stage">>].

%% What other Devices get in a graph report: never the output's name.
reported(Meter) -> maps:with([<<"peak_db">>,<<"rms_db">>,<<"meter_age_ms">>|?KNOB],Meter).
