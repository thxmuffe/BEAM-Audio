%% CLI presentation/lifecycle only. Device behavior and readiness live in OTP APIs.
-module(ba_cli).
-export([main/2,spec/1,new_device/2]).
-import(swarm_cli,[request/2,timeout/1,emit/1,session_source/1,
                   names/1,one_name/1,scalar/2,fail/2,history_target/1,remaining/1]).
-ifdef(TEST).
-export([devices_plan/3,kill_process/1,kill_process/2,kill_names/1,recover_stale/3,process_scan_result/1]).
-endif.
main(Args0,Root) ->
    %% Compact invitations omit the default Reception; parsing needs app defaults
    %% before a Device has been started (notably the monitor invitation file).
    _=application:load(ba_device),
    %% Output is UTF-8 (JSON, names, "…"); escript's default Latin-1 would
    %% print other characters as \x{2026}, which is not JSON.
    _=[io:setopts(D,[{encoding,unicode}]) || D <- [standard_io,standard_error]],
    Program=os:getenv("BA_CLI_NAME","beamaudio"),
    %% A product launcher may add commands without changing the core CLI.
    Args=case os:getenv("BA_CLI_EXTENSION") of
        false -> Args0;
        Module -> Extension=list_to_atom(Module),Extension:configure(Args0)
    end,
    try case Args of
        [V] when V=:="--version";V=:="version" -> io:put_chars([version(),"\n"]);
        _ -> case ba_cli_grammar:normalize(Args) of
        Words -> case lists:member("--help",Words) of
        true -> case [A || A <- Words,A=/="--help"] of
            [] -> io:put_chars([version(),"\n",help(Program)]);
            Command -> io:put_chars(argparse:help(spec(Root),#{progname => Program,command => Command}))
        end;
        false -> case argparse:parse(Words,spec(Root),#{progname => Program}) of
            {ok,A,_,#{handler := F}} -> F(A);
            {error,R} -> io:format(standard_error,"~ts~n",[argparse:format_error(R)]),halt(2)
        end
    end end
    end
    catch
        throw:{cli_error,Code,Detail} -> io:put_chars(standard_error,[json:encode(Detail),$\n]),halt(Code);
        Class:Reason:Stack ->
            %% Presentation failures belong to this CLI, not the Device's log.
            %% Report locations only: exception terms/arguments may carry secrets.
            Tag=case Reason of ReasonAtom when is_atom(ReasonAtom) -> ReasonAtom;T when is_tuple(T),tuple_size(T)>0,is_atom(element(1,T)) -> element(1,T);_ -> unknown end,
            Trace=[#{module => M,function => F,line => proplists:get_value(line,Info,0)} || {M,F,_,Info} <- Stack],
            logger:remove_handler(default),
            logger:add_handler(default,logger_std_h,#{config => #{type => standard_error,sync_mode_qlen => 0}}),
            logger:error(#{event => cli_failed,class => Class,reason => Tag,locations => Trace}),
            logger_std_h:filesync(default),halt(1)
    end.
%% This CLI's own version. A running Device can be older: status shows each one's.
version() -> ["BEAM Audio ",ba_settings:app(build,"development")].

session_calibration() -> os:getenv("BA_CLI_CALIBRATION")=:="session".

response_help() ->
    case ba_response_setting:controller() of
        undefined -> "0 to 10000 ms";
        _ -> "0 to 10000 ms or automatic (automatic-4 to automatic+4)"
    end.

help(Program) ->
    Calibration=case session_calibration() of
        true -> "run a Session round with automatic correction";
        false -> "measure locally or run a Session round"
    end,
    [string:replace(ba_cli_grammar:help(response_help(),Calibration),"beamaudio",Program,all),
     application:get_env(ba_device,cli_help,[])].

spec(Root) ->
    Common=[#{name => beamvm,long => "-beamvm",type => {string,["separate","shared"]},default => "separate",
              help => "Start silent test Devices in one shared VM, or separate VMs (default)."},
            #{name => devicename,long => "-devicename",type => string},
            #{name => json,long => "-json",action => {store,true},default => false},
            #{name => select,long => "-select",type => string,
              help => "Devices whose name matches this regular expression (written /re/ or re), instead of --devicename."},
            #{name => yes,long => "-yes",action => {store,true},default => false,
              help => "Confirm a destructive command (stop, kill) that applies to more than one Device."},
            #{name => timeout,long => "-timeout",type => string,default => "120s"}],
    Device=fun(F,Extra) -> #{arguments => Extra,handler => fun(A) -> F(A) end} end,
    Kill=Device(fun kill/1,[#{name => all,long => "-all",action => {store,true},default => false}]),
    ListScope=#{name => all,long => "-all",action => {store,true},
                help => "Compatibility flag. All known Session Devices are included by default."},
    Inspect=Device(fun swarm_cli:inspect_device/1,[#{name => deviceid,long => "-deviceid",type => string},
        #{name => state,long => "-state",action => {store,true},default => false,help => "Inspect the target Device's own neighbours, Device list and audio state (requires updated runtime)."}]),
    Pages=#{name => max_pages,long => "-max-pages",type => {integer,[{min,1}]},
            help => "Stop after this many pages, preserving the more flag."},
    Since=#{name => since_ms,long => "-since-ms",type => {integer,[{min,0}]},default => 0,
            help => "Newest first, stop at the page that reaches events older than this UTC milliseconds (default all)."},
    #{help => "Real headless BEAM Audio Devices; no UI or Distributed Erlang.",arguments => Common,commands => (application:get_env(ba_device,cli_commands,#{}))#{
      "list" => #{help => "Print the Session and Device list once, without a row limit. With --json, print responder names and IDs.",
          arguments => [ListScope,
          #{name => die_off,long => "-die-off",type => {integer,[{min,1},{max,swarm_collection:max_ms()}]},default => 5000,help => "Milliseconds without a new answer."},
          #{name => t_max,long => "-t-max",type => {integer,[{min,1},{max,swarm_collection:max_ms()}]},default => swarm_collection:max_ms(),help => "Maximum request lifetime in milliseconds."}],
          handler => fun(A) -> swarm_cli:list_devices(A,fun ba_cli_monitor:print_once/2) end},
      "speaker" => #{help => "Every speaker in the Session, a row per channel: volume, level, measured and applied offset. --select picks Devices by name.",
          handler => fun(A) -> ba_cli_endpoints:run(<<"speakers">>,A) end},
      "microphone" => #{help => "Every microphone in the Session, a row per channel, in the same form as speakers.",
          handler => fun(A) -> ba_cli_endpoints:run(<<"microphones">>,A) end},
      "monitor" => #{help => "Refresh up to 20 other Devices per Session. Add --once for a single frame.",
          arguments => [ListScope,
          #{name => invitation_file,long => "-invitation-file",type => string},
          #{name => no_user_state,long => "-no-user-state",action => {store,true},default => false,
            help => "Ignore remembered monitor Session and automatic observer selection; do not save this selection."},
          #{name => once,long => "-once",action => {store,true},default => false},
          #{name => hold,long => "-hold",action => {store,true},default => false,
            help => "Stop the monitored Device when this monitor ends, also when its console or terminal window closes."},
          #{name => streams,long => "-streams",action => {store,true},default => false,
            help => "Print a flat JSON list of open audio streams and exit."},
          #{name => output,long => "-output",type => {string,["graph"]},
            help => "graph: collect the whole Session's graph, print it as JSON and exit."},
          #{name => watch,long => "-watch",action => {store,true},default => false,
            help => "With --output graph: ask every Device to report on an interval and read what has arrived, instead of one collection. Waits for every Device the Session knows, or --wait (default 30s)."},
          #{name => until,long => "-until",type => {atom,[joined,settled,playing,silent]},
            help => "With --output graph: collect again until this holds (exit 0) or --wait passes (exit 1)."},
          #{name => wait,long => "-wait",type => string,
            help => "Graph collection duration (default 10s, maximum 120s). Without --until, wait the full time and return available reports; with --until, bound retries (default 120s)."},
          #{name => expect,long => "-expect",type => {integer,[{min,1}]},
            help => "Devices the Session should have, the Monitor included (default: those present)."},
          #{name => createsession,long => "-createsession",action => {store,true},default => false,
            help => "Start an audio-less Monitor Device in a new Session, print it and exit."},
          #{name => reception,long => "-reception",type => string},
          #{name => metrics,long => "-metrics",action => {store,true},default => false},
          #{name => details,long => "-details",action => {store,true},default => false,
            help => "Show signing ID prefixes and any reported delay when space allows."},
          #{name => interval,long => "-interval",type => {integer,[{min,500},{max,10000}]},default => 5000,
            help => "Pause between fresh collections, in milliseconds; each collection takes up to five seconds."},
          #{name => relay_only,long => "-relay-only",action => {store,true},default => false,
            help => "Direct neighbour paths use only TURN relays (tests the relay). Applies when this starts the Device."}],
          handler => fun(A) -> ba_cli_monitor:run(A,Root) end},
      "web" => #{arguments => [#{name => assets,long => "-assets",type => string},
          #{name => web_port,long => "-web-port",type => {integer,[{min,0},{max,65535}]},
            help => "The web service's port: 8766 unless it already runs on another."},
          #{name => no_open,long => "-no-open",action => {store,true},default => false}],
          help => "Start the standard Device with the web service (if it is not running), print its URL and open it.",
          handler => fun(A) -> web(A,Root) end},
      "status" => #{help => "State of the Devices running on this machine: Session, peers, speaker, debug (JSON with --json).",
          arguments => [],handler => fun status/1},
      "config" => #{commands => #{"get" => #{help => "Show a Device setting: the running Device's, or with --mac the Mac app's saved file.",
          arguments => [#{name => key,type => string},
            #{name => mac,long => "-mac",action => {store,true},default => false}],
          handler => fun config_get/1},
        "set" => #{help => "Change a Device setting: running Device (saved too) and, with --mac, the Mac app's saved file.",
          arguments => [#{name => key,type => string},#{name => value,type => string},
            #{name => mac,long => "-mac",action => {store,true},default => false,
              help => "Also edit the Mac app's user.device.config (quit the app first; a running app rewrites its file)."}],
          handler => fun config_set/1}}},
      "statistics" => #{help => "Same as measure --counters. Accumulated packet losses, retries, recoveries and secondary-stream switches of every Device in the Session (JSON).",
          arguments => [ListScope,#{name => wait,long => "-wait",type => string,help => "Collection time (default 10s, maximum 120s)."}],
          handler => fun ba_cli_statistics:run/1},
      "responsetime" => #{help => "Set Session response time.",
                          arguments => [#{name => value,type => string,help => response_help()}],
                          handler => fun response_time/1},
      "calibrate" => #{help => case session_calibration() of
                       true -> "Run an audible Session calibration round with automatic correction.";
                       false -> "Play audible sweeps on this Device and measure each local speaker/microphone pair (macOS). "
                       "--all: a Session round, as Chat /calibrate: this Device and its neighbours (up to 8) play and record; prints this Device's result." end,
                       arguments => [#{name => all,long => "-all",action => {store,true},default => false}],
                       handler => fun(A) -> calibrate(A#{all => session_calibration() orelse maps:get(all,A)}) end},
      "measure" => #{help => "Measurements. --counters: accumulated packet losses, retries, recoveries and stream switches "
                   "(the local Device; --all: every Device in the Session). --output-sync: an audible Session round that changes no delay (`apply` does). "
                   "--clock-sync: each Device's own reading of UTC. Otherwise opt-in sampling in runtime memory; no switch prints its status.",
          arguments => [#{name => output_sync,long => "-output-sync",action => {store,true},default => false},
            #{name => clock_sync,long => "-clock-sync",action => {store,true},default => false},
            #{name => counters,long => "-counters",action => {store,true},default => false},
            ListScope,#{name => wait,long => "-wait",type => string,help => "Collection time for --counters (default 10s, maximum 120s)."},
            #{name => start,long => "-start",action => {store,true},default => false},
            #{name => stop,long => "-stop",action => {store,true},default => false},
            #{name => read,long => "-read",action => {store,true},default => false},
            #{name => all_pages,long => "-all-pages",action => {store,true},default => false,
              help => "With read, emit one JSON page per line from a stopped run."},
            #{name => record,long => "-record",action => {store,true},default => false},
            #{name => interval,long => "-interval",type => {integer,[{min,1},{max,60000}]},default => 250,
              help => "Sampling interval in milliseconds."},
            #{name => sources,long => "-sources",type => string,default => "audio,clock,network,runtime"},
            #{name => run,long => "-run",type => string},
            #{name => 'after',long => "-after",type => {integer,[{min,0}]},default => 0},
            #{name => limit,long => "-limit",type => {integer,[{min,1},{max,250}]},default => 100},
            #{name => name,long => "-name",type => string},
            #{name => value,long => "-value",type => string}],
          handler => fun(#{counters := true}=A) -> ba_cli_statistics:run(A);
                        (#{output_sync := true}=A) -> measure_outputs(A);
                        (#{clock_sync := true}=A) -> ba_cli_endpoints:clocks(A);
                        (A) -> swarm_cli_measurements:run(A) end},
      "apply" => #{help => "Every Device of the latest round applies the output delays it measured there.",
          handler => fun apply_outputs/1},
      "join" => Device(fun swarm_cli:join/1,[#{name => link,long => "-link",type => string,required => true}]),
      "leave" => #{help => "Leave a Session: the one named by its link or ID, all of this Device's, or its first open one.",
          arguments => [#{name => all,long => "-all",action => {store,true},default => false},
                        #{name => session,long => "-session",type => string,help => "The Session's link or ID."}],
          handler => fun swarm_cli:leave/1},
      "new" => #{commands => #{
          "session" => Device(fun swarm_cli:new_session/1,[#{name => sessionname,long => "-name",type => string,default => "Session"}]),
          "device" => Device(fun(A) -> emit(new_device(A,Root)) end,
          [#{name => observer,long => "-monitor-only",action => {store,true},default => false},
           #{name => next_instance,long => "-next-instance",action => {store,true},default => false},
           #{name => createsession,long => "-createsession",action => {store,true},default => false},
           #{name => joinsession,long => "-joinsession",type => string},
           #{name => enable,long => "-enable",type => string},
           #{name => reception,long => "-reception",type => string},
           #{name => until,long => "-wait",type => {string,["endpoint","admitted","ready"]},default => "admitted"},
           #{name => web_assets,long => "-web-assets",type => string},
           #{name => web_port,long => "-web-port",type => {integer,[{min,0},{max,65535}]},default => 8766},
           #{name => relay_only,long => "-relay-only",action => {store,true},default => false,
            help => "Direct neighbour paths use only TURN relays (tests the relay). Applies when this starts the Device."}])}},
      "devices" => #{help => "Run COUNT numbered Devices (PREFIX-1 to PREFIX-COUNT) in the running Monitor's Session, "
                   "or in --devicename's: start the missing ones, stop the ones above COUNT, highest first. 0 stops them all.",
          arguments => [#{name => count,type => {integer,[{min,0},{max,1000}]}},
           #{name => prefix,long => "-prefix",type => string,default => "device"},
           #{name => enable,long => "-enable",type => string},
           #{name => reception,long => "-reception",type => string}],
          handler => fun(A) -> emit(devices(A,Root)) end},
      "control" => #{help => "Put a local Device on air (the Monitor grants it on_air; returns once it streams "
                   "to a neighbour) or off air.",
          arguments => [#{name => onair,long => "-onair",type => {atom,[true,false]},required => true}],
          handler => fun(A) -> emit(control(A)) end},
      %% scripts/cli/beamaudio runs it (scripts/session-report); here only for the help.
      "report" => #{help => "Session measurements as a web page. All options: beamaudio report --help.",
          arguments => [#{name => ui,long => "-ui",type => boolean,action => {store,true},default => false,
              help => "Keep collecting; reload the page for newer readings."},
             #{name => summary,long => "-summary",type => boolean,action => {store,true},default => false,
              help => "Print a short JSON summary instead, for an AI or a script."}],
          handler => fun(_) -> fail(2,<<"Write report first: beamaudio report [--OPTIONS].">>) end},
      "inspect" => Inspect#{commands => #{
          "joins" => Device(fun(A) -> swarm_cli:inspect_events(joins,A) end,[Since,
              #{name => after_seq,long => "-after-seq",type => {integer,[{min,0}]},help => "Join events after this sequence, paired with --history-id."},
              #{name => history_id,long => "-history-id",type => string,help => "History generation for --after-seq. A reset returns retained history."}]),
          "streams" => Device(fun inspect_streams/1,[Since,Pages,
              #{name => before_seq,long => "-before-seq",type => {integer,[{min,1},{max,ba_json:max_count()}]},
                help => "Read stream events older than this sequence."}]),
          "levels" => Device(fun inspect_levels/1,[Pages,
              #{name => from_ms,long => "-from-ms",type => {integer,[{min,0}]},help => "Inclusive UTC milliseconds (default last minute)."},
              #{name => to_ms,long => "-to-ms",type => {integer,[{min,0}]},help => "Inclusive UTC milliseconds (default now)."}]),
          "logs" => Device(fun swarm_cli:download_log/1,
              [#{name => output,long => "-output",type => string,required => true},
               #{name => log,long => "-log",type => string,default => "runtime.log"},
               #{name => tail,long => "-tail",type => {integer,[{min,1},{max,1048576}]},help => "Download only the last N bytes."}]),
          "device" => Device(fun swarm_cli:inspect_device/1,[]),
          "session" => Device(fun swarm_cli:inspect_session/1,[#{name => sessionid,long => "-sessionid",type => string,required => true}])}},
      "get" => #{commands => #{
          "methods" => #{handler => fun(_) -> emit(swarm_device_api:methods(owner)) end},
          "devices" => Device(fun swarm_cli:get_devices/1,[]),
          "web" => Device(fun(A) ->
              R=request(one_name(A),#{<<"method">> => <<"snapshot">>}),
              case maps:get(<<"web_url">>,maps:get(<<"managed">>,R),null) of
                  null -> fail(1,<<"This Device has no web service. Start it with: beamaudio ui">>);
                  URL -> scalar(URL,A)
              end
          end,[]),
          "session" => Device(fun(A) -> scalar(swarm_cli:get_session(A),A) end,[]),
          "invitation" => Device(fun swarm_cli:invitation/1,[])}},
      "history" => #{commands => #{"device" => Device(fun(A) -> emit(request(one_name(A),#{<<"method">> => <<"configuration">>})) end,[])}},
      "undo" => #{commands => #{"device" => Device(fun(A) -> swarm_cli:history_action(A,<<"undo">>) end,[])}},
      "redo" => #{commands => #{"device" => Device(fun(A) -> swarm_cli:history_action(A,<<"redo">>) end,[])}},
      "set" => #{commands => #{"device" => Device(fun set_device/1,
          [#{name => enable,long => "-enable",type => string,default => ""},#{name => disable,long => "-disable",type => string,default => ""}])}},
      "forget" => #{commands => #{"session" => Device(fun swarm_cli:forget_session/1,
          [#{name => sessionid,long => "-sessionid",type => string,required => true}])}},
      "call" => #{commands => #{"device" => Device(fun swarm_cli:call_device/1,
          [#{name => request,long => "-request",type => string,default => "-",
             help => "Device API JSON object; omit or use - to read standard input through EOF."}])}},
      "wait" => #{commands => #{"device" => Device(fun(A) -> emit(wait(names(A),maps:get(until,A),timeout(A))) end,
          [#{name => until,long => "-until",type => {string,["endpoint","admitted","ready","audio-flowing"]},default => "ready"}])}},
      "stop" => #{commands => #{"device" => Device(fun(A) -> stop(A,<<"stop">>) end,[#{name => all,long => "-all",action => {store,true},default => false}])}},
      "kill" => Kill#{help => "Kill all local CLI Devices by default; --devicename selects specific Devices.",
          commands => #{"device" => Device(fun kill/1,[])}}
    }}.
%% Use the core UI unless a host explicitly supplies its own assets.
web(A,Root) ->
    Name=one_name(A),
    case ba_cli_store:read(Name) of
        {error,not_running} -> new_device(A#{web_assets => web_assets(A,Root),createsession => false,until => "endpoint"},Root);
        {ok,Record} ->
            case swarm_cli_device:call(Record,#{<<"method">> => <<"snapshot">>}) of
                {error,_} ->
                    case recover_stale(Name,Record,fun instance_pids/1) of
                        true -> new_device(A#{web_assets => web_assets(A,Root),createsession => false,until => "endpoint"},Root);
                        false -> ok
                    end;
                _ -> ok
            end;
        _ -> ok
    end,
    #{<<"managed">> := Managed}=request(Name,#{<<"method">> => <<"snapshot">>}),
    %% Select this launcher's UI even when another launcher started the service.
    URL=case Managed of
        #{<<"can_start_web">> := true} ->
            Assets=list_to_binary(filename:absname(web_assets(A,Root))),
            Request=case maps:find(web_port,A) of
                {ok,Port} -> #{<<"assets">> => Assets,<<"port">> => Port};
                error when is_binary(map_get(<<"web_url">>,Managed)) -> #{<<"assets">> => Assets};
                error -> #{<<"assets">> => Assets,<<"port">> => 8766}
            end,
            Reply=request(Name,Request#{<<"method">> => <<"start_web">>}),
            case maps:get(<<"error">>,Reply,null) of
                null -> maps:get(<<"web_url">>,maps:get(<<"managed">>,Reply));
                Error -> fail(1,Error)
            end;
        #{<<"web_url">> := Existing} when is_binary(Existing) -> Existing;
        _ -> fail(1,<<"This older Device needs a one-time restart to support starting the web service.">>)
    end,
    case maps:get(no_open,A,false) of
        true -> ok;
        false -> open_browser(binary_to_list(URL))
    end,
    scalar(URL,A).

%% A failed endpoint alone does not prove death: a live VM can be busy or
%% restarting its listener. Reclaim only after its random instance has no OS
%% process, and the record still belongs to that instance. Keep saved state.
recover_stale(Name,#{<<"instance">> := Instance}=Record,FindPids) ->
    case re:run(Instance,"^[0-9A-F]{32}$",[{capture,none}]) of
        match ->
            case {FindPids(binary_to_list(Instance)),ba_cli_store:read(Name)} of
                {[],{ok,Record}} -> ok=ba_cli_store:remove_records(Name),true;
                _ -> false
            end;
        nomatch -> false
    end;
recover_stale(_,_,_) -> false.

web_assets(A,Root) ->
    case {maps:find(assets,A),os:getenv("BA_WEB_ASSETS")} of
        {{ok,Dir},_} -> Dir;
        {error,false} -> default_assets(Root);
        {error,Dir} -> Dir
    end.
default_assets(Root) ->
    Dir=filename:join([Root,"builds","Apps","webapp","assets"]),
    case filelib:is_regular(filename:join(Dir,"index.html")) of
        true -> filename:absname(Dir);
        false -> fail(2,<<"Run bash src/Apps/webapp/build.sh, supply --assets DIR or set BA_WEB_ASSETS.">>)
    end.
open_browser(URL) ->
    Command=case os:type() of {unix,darwin} -> "open"; {win32,_} -> "cmd /c start \"\""; _ -> "xdg-open" end,
    _=os:cmd(Command++" \""++URL++"\""),ok.
new_device(A,Root) ->
    %% Check --timeout before launching: a rejected value must not leave a runtime behind.
    Timeout=timeout(A),
    {Name,Predicate}=launch(A,Root),
    wait_launched([Name],Predicate,Timeout).
%% Start one Device's runtime; it is not ready yet. Returns its name and what to wait for.
launch(A,Root) ->
    BaseName=one_name(A),Enabled=capabilities(maps:get(enable,A,"")),
    Create=maps:get(createsession,A),Join=maps:get(joinsession,A,undefined),
    case Create andalso Join=/=undefined of true -> fail(2,<<"Choose createsession or joinsession, not both.">>);false -> ok end,
    %% Observation and control are platform independent; audio needs the
    %% engine built for this platform (macOS, Windows).
    case Enabled=/=[] andalso not filelib:is_regular(ba_audio_engine:program(filename:join(Root,"builds"))) of
        true -> fail(2,<<"Missing audio engine; run bash src/Apps/cli/build.sh (Windows: python scripts/platforms/Windows/build-engine.py).">>);
        false -> ok
    end,
    VM=maps:get(beamvm,A,"separate"),
    case VM=:= "shared" andalso (Enabled=/=[] orelse maps:is_key(web_assets,A) orelse
            maps:get(observer,A,false) orelse maps:get(relay_only,A,false)) of
        true -> fail(2,<<"Shared VMs support silent Devices only. Use separate for audio, web, Monitor or relay-only.">>);
        false -> ok
    end,
    Instance=binary_to_list(ba_hex:random(16)),
    %% Unix uses an owner-only socket. Windows OTP has no AF_UNIX in gen_tcp, so
    %% the Device publishes a loopback port instead; every request still needs
    %% the random instance secret from the owner's private process record.
    Endpoint=case os:type() of
        {win32,_} -> #{};
        _ -> #{socket => list_to_binary(filename:join("/tmp","ba-device-"++Instance++".sock"))}
    end,
    Mode=case {Create,Join} of {true,_} -> <<"create">>;{_,undefined} -> <<"idle">>;_ -> <<"join">> end,
    C0=Endpoint#{beamvm => list_to_binary(VM),instance => list_to_binary(Instance),name => list_to_binary(BaseName),mode => Mode,enabled => case maps:is_key(enable,A) of true -> Enabled;false -> null end,reception => case maps:find(reception,A) of {ok,Reception} -> list_to_binary(Reception);error -> null end,
        observer => maps:get(observer,A,false),relay_only => maps:get(relay_only,A,false),invitation => case Join of undefined -> null;_ -> list_to_binary(Join) end},
    Candidate=case maps:find(web_assets,A) of
        error -> C0;
        {ok,Assets} ->
            case filelib:is_dir(Assets) andalso filelib:is_regular(filename:join([Root,
                    "builds/Apps/webapp/default/lib/ba_device_web/ebin/ba_device_web.app"])) of
                true ->
                    WebPort=maps:get(web_port,A,8766),ok=free_port(WebPort),
                    C0#{web => #{assets => list_to_binary(filename:absname(Assets)),port => WebPort}};
                false -> fail(2,<<"Check --web-assets and build the service: bash src/Apps/webapp/build.sh.">>)
            end
    end,
    {Name,D}=case ba_cli_store:reserve(BaseName,maps:get(next_instance,A,false),maps:with([instance,name,socket,beamvm],Candidate)) of
        {ok,N,Directory} -> {N,Directory};
        {error,already_running} -> fail(1,#{error => <<"Device is already running, starting, or has a stale process record. Inspect/stop it before retrying.">>,device => BaseName});
        {error,R} -> fail(1,R)
    end,
    C=Candidate#{name := list_to_binary(Name)},Record=filename:join(D,"running.json"),
    try
        ok=ba_cli_store:write(filename:join(D,"launch.json"),C),
        case VM of
            "shared" -> ba_cli_shared:launch(Name,Instance,fun() -> detached(Root,ba_cli_shared,[Root,ba_cli_store:home()],D) end);
            "separate" -> detached(Root,ba_cli_device,[D,Instance,Root],D)
        end
    catch _:_ -> ba_cli_store:remove(Record),ba_cli_store:remove(filename:join(D,"launch.json")),fail(1,<<"Could not launch Device runtime.">>) end,
    {Name,case Mode of <<"idle">> -> "endpoint";_ -> maps:get(until,A,"admitted") end}.
free_port(Port) ->
    case gen_tcp:listen(Port,[{ip,{127,0,0,1}},{reuseaddr,true}]) of
        {ok,L} -> gen_tcp:close(L);
        {error,eaddrinuse} -> fail(1,#{error => <<"Another program already uses the web port. Stop it or choose another with --web-port.">>,port => Port});
        {error,_} -> ok
    end.
detached(Root,Module,Extra,D) ->
    Erl=os:find_executable("erl"),
    Paths=filelib:wildcard(filename:join([Root,"builds/intermediates/control/default/lib","*","ebin"])),
    Args=["+S","2:2","+SDcpu","1","+SDio","1","-detached","-noshell","-noinput","-start_epmd","false","-pa"]++Paths++
         ["-s",atom_to_list(Module),"boot","-extra"|Extra],
    Port=open_port({spawn_executable,Erl},[binary,exit_status,{env,[{"BA_IDENTITY_SEED",false},{"ERL_CRASH_DUMP",filename:join(D,"erl_crash.dump")} ]},{args,Args}]),
    receive {Port,{exit_status,0}} -> ok;{Port,{exit_status,_}} -> error(runtime_launch_failed) after 5000 -> error(runtime_launch_timeout) end.

%% beamaudio devices COUNT: the numbered Devices join the Session of one local
%% Device (the running Monitor unless --devicename names another) all at once.
devices(A,Root) ->
    Prefix=maps:get(prefix,A),
    case length(Prefix)=<40 andalso ba_cli_store:valid_name(Prefix) of true -> ok;false -> fail(2,<<"Use a prefix of 1 to 40 letters/digits, underscore or dash.">>) end,
    {Start,Stop}=devices_plan(Prefix,ba_cli_store:names(),maps:get(count,A)),
    Stopped=stop_names(Stop,<<"stop">>,timeout(A)),
    Started=case Start of
        [] -> [];
        _ ->
            Invitation=maps:get(<<"result">>,request(session_source(A),#{<<"method">> => <<"invitation">>})),
            Join=(maps:with([enable,reception,timeout,beamvm],A))#{createsession => false,joinsession => binary_to_list(Invitation)},
            Names=[element(1,launch(Join#{devicename => N},Root)) || N <- Start],
            _=wait_launched(Names,"admitted",timeout(A)),Names
    end,
    #{devices => maps:get(count,A),started => [list_to_binary(N) || N <- Started],stopped => Stopped}.
%% On air: on_air from the Monitor if needed, the broadcast on, then a stream
%% open to a neighbour. Off air: the broadcast off. --timeout bounds it.
control(A) ->
    Name=one_name(A),Until=erlang:monotonic_time(millisecond)+timeout(A),
    case maps:get(onair,A) of
        true ->
            case on_air(Name) of
                true -> ok;
                false ->
                    Id=maps:get(<<"device">>,request(Name,#{<<"method">> => <<"snapshot">>})),
                    _=request(session_source(maps:remove(devicename,A)),#{<<"method">> => <<"grant_privilege">>,
                        <<"device">> => Id,<<"privilege">> => <<"on_air">>}),
                    await(fun() -> on_air(Name) end,Until,<<"No on_air privilege arrived.">>)
            end,
            broadcast(Name,true,Until),
            %% Its own graph knows only its own end of each stream.
            await(fun() -> lists:any(fun(#{<<"provider_endpoint">> := #{<<"open">> := true,<<"connected">> := true}}) -> true;
                                        (_) -> false end,
                maps:get(<<"edges">>,maps:get(<<"stream_graph">>,
                    maps:get(<<"result">>,request(Name,#{<<"method">> => <<"connection_graph">>})),#{}),[]))
            end,Until,<<"On air, but no stream opened to a neighbour.">>);
        false -> broadcast(Name,false,Until)
    end,
    #{device => list_to_binary(Name),on_air => maps:get(onair,A)}.
on_air(Name) ->
    lists:member(<<"on_air">>,maps:get(<<"privileges">>,maps:get(<<"session">>,request(Name,#{<<"method">> => <<"snapshot">>})),[])).
broadcast(Name,On,Until) ->
    Id=ba_hex:random(16),
    _=request(Name,#{<<"method">> => <<"audio_control">>,<<"control">> => <<"broadcast">>,<<"enabled">> => On,<<"request_id">> => Id}),
    Want=case On of true -> <<"running">>;false -> <<"disabled">> end,
    await(fun() ->
        Handler=maps:get(<<"handler">>,request(Name,#{<<"method">> => <<"snapshot">>}),#{}),
        Control=maps:get(<<"broadcast">>,maps:get(<<"current">>,maps:get(<<"audio_controls">>,Handler,#{}),#{}),#{}),
        case maps:get(<<"request_id">>,Control,null)=:=Id andalso maps:get(<<"state">>,Control) of
            <<"completed">> -> maps:get(<<"state">>,maps:get(<<"broadcast">>,maps:get(<<"audio">>,Handler,#{}),#{}),null)=:=Want;
            S when S=:=<<"failed">>;S=:=<<"superseded">> -> fail(1,#{error => <<"Broadcast switch failed.">>,control => Control});
            _ -> false
        end
    end,Until,<<"The broadcast switch did not complete.">>).
await(Done,Until,Error) ->
    case Done() of
        true -> ok;
        false ->
            case erlang:monotonic_time(millisecond)>=Until of
                true -> fail(1,Error);
                false -> receive after 200 -> await(Done,Until,Error) end
            end
    end.
%% Which of PREFIX-1..PREFIX-COUNT to start, and which running ones above COUNT
%% to stop, highest first.
devices_plan(Prefix,Running,Count) ->
    Numbers=[I || N <- Running,{match,[D]} <- [re:run(N,"^"++Prefix++"-([1-9][0-9]*)$",[{capture,all_but_first,list}])],I <- [list_to_integer(D)]],
    Name=fun(I) -> Prefix++"-"++integer_to_list(I) end,
    {[Name(I) || I <- lists:seq(1,Count),not lists:member(I,Numbers)],
     [Name(I) || I <- lists:reverse(lists:sort(Numbers)),I>Count]}.
check_startup(#{<<"managed">> := #{<<"startup_error">> := E}}) when E=/=null -> fail(1,E);
check_startup(_) -> ok.
%% A Device has its process record from before its launch. Without one it has
%% already ended, and there is nothing left to wait for.
wait_launched(Ns,Predicate,Timeout) ->
    wait_loop(Ns,Predicate,erlang:monotonic_time(millisecond)+Timeout,maps:from_list([{list_to_binary(N),#{launched => true}} || N <- Ns]),0).
wait(Ns,Predicate,Timeout) -> wait_loop(Ns,Predicate,erlang:monotonic_time(millisecond)+Timeout,#{},0).
wait_loop(Ns,P,Until,Previous,Stable) ->
    Views=maps:from_list([{list_to_binary(N),poll(N,maps:get(list_to_binary(N),Previous,#{}))} || N <- Ns]),
    Ready=lists:all(fun(V) -> maps:get(<<"satisfied">>,V,false) end,[predicate(P,V) || V <- maps:values(Views)]),
    case {Ready,Stable,erlang:monotonic_time(millisecond)>=Until} of
        {true,_,_} when P=/="audio-flowing" -> #{state => ready,condition => list_to_binary(P),devices => Views};
        {true,S,_} when S>=3 -> #{state => ready,condition => list_to_binary(P),devices => Views};
        {_,_,true} -> fail(1,#{error => readiness_timeout,condition => list_to_binary(P),devices => Views});
        _ ->
            %% Poll shared state predicates; the delay bounds query load, never
            %% substitutes for readiness. Require sustained fresh counter progress.
            receive after 250 -> ok end,
            wait_loop(Ns,P,Until,Views,case Ready of true -> Stable+1;false -> 0 end)
    end.
poll(N,Previous) ->
    case ba_cli_store:read(N) of
        {ok,R} -> case swarm_cli_device:call(R,#{<<"method">> => <<"readiness">>,<<"previous">> => maps:get(<<"progress">>,Previous,#{})}) of
            {ok,#{<<"result">> := V}=Reply} -> check_startup(Reply),
                case maps:get(<<"failures">>,V,[]) of [] -> V;Fs -> fail(1,#{device => list_to_binary(N),error => Fs}) end;
            _ -> maps:merge(#{<<"endpoint">> => false},maps:with([launched],Previous))
        end;
        {error,not_running} when is_map_key(launched,Previous) ->
            fail(1,#{device => list_to_binary(N),error => <<"The Device ended while starting.">>,
                     log => list_to_binary(ba_cli_store:log_path(N))});
        _ -> #{<<"endpoint">> => false}
    end.
predicate(P,V) -> V#{<<"satisfied">> => maps:get(list_to_binary(P),V,false)}.
%% One JSON object per page. Never hold an entire remote history in the CLI.
inspect_streams(A) ->
    swarm_cli:inspect_events({<<"streams_before">>,<<"streams">>,<<"decision_graph">>,
                              fun stream_graph/3},A).

stream_graph(Id,Page,Rows) ->
    ba_stream_metrics:graph([R#{<<"device">> => Id,<<"history_id">> => maps:get(<<"history_id">>,Page),
        <<"session">> => maps:get(<<"session">>,Page)} || R <- Rows]).

inspect_levels(A) ->
    {Name,Id}=history_target(A),
    To=maps:get(to_ms,A,erlang:system_time(millisecond)),
    From=maps:get(from_ms,A,max(0,To-60000)),
    From=<To orelse fail(2,<<"--from-ms must not exceed --to-ms.">>),
    level_pages(Name,Id,From,To,undefined,maps:get(max_pages,A,infinity)).

level_pages(Name,Id,From,To,Previous,Left) ->
    Query=#{<<"method">> => <<"inspect">>,<<"device">> => Id,<<"from_ms">> => From,<<"to_ms">> => To},
    case request(Name,Query) of
        #{<<"error">> := null,<<"result">> := #{<<"samples">> := Rows,<<"more">> := More}=Page}=Reply ->
            ok=ba_level_history:validate(Page,From,To),
            History=maps:get(<<"history_id">>,Page),
            Truncated=maps:get(<<"dropped">>,Page)>0 andalso maps:get(<<"oldest_ms">>,Page)>From,
            Previous=:=undefined orelse (Previous=:=History andalso not Truncated) orelse
                fail(1,<<"Level history restarted or rolled past the requested range during download.">>),
            emit(Page#{<<"session">> => maps:get(<<"session_id">>,Reply,null),
                        <<"truncated">> => Truncated,<<"device">> => Id,<<"from_ms">> => From,<<"to_ms">> => To}),
            case More andalso Left=/=1 of
                true -> level_pages(Name,Id,maps:get(<<"at_ms">>,lists:last(Rows))+1,To,History,remaining(Left));
                false -> ok
            end;
        #{<<"error">> := Error} when Error=/=null -> fail(1,Error);
        _ -> fail(1,<<"Device did not return level history. Check both runtime versions.">>)
    end.

set_device(A) ->
    N=one_name(A),On=capabilities(maps:get(enable,A)),Off=capabilities(maps:get(disable,A)),
    case [K || K <- On,lists:member(K,Off)] of [] -> ok;_ -> fail(2,<<"A capability cannot be both enabled and disabled.">>) end,
    Patch=maps:from_list([{K,B} || {Ks,B} <- [{On,true},{Off,false}],K <- Ks]),
    R=request(N,#{<<"method">> => <<"snapshot">>}),
    emit(request(N,#{<<"method">> => <<"capabilities">>,<<"consent">> => Patch,
        <<"expected_revision">> => maps:get(<<"revision">>,maps:get(<<"configuration">>,R)),
        <<"request_id">> => ba_hex:random(16)})).
%% One row per running local Device, or the named ones.
status(A) ->
    Names=case maps:is_key(devicename,A) of true -> names(A);false -> ba_cli_store:names() end,
    Rows=[status_row(N) || N <- Names],
    case maps:get(json,A,false) of
        true -> emit(Rows);
        false when Rows=:=[] -> io:put_chars([version(),"\nNo local Devices are running.\n"]);
        false -> io:put_chars([version(),"\n",[status_line(R) || R <- Rows]])
    end.
status_row(N) ->
    try request(N,#{<<"method">> => <<"snapshot">>}) of
        S ->
            Session=maps:get(<<"session">>,S,#{}),Live=maps:get(<<"live">>,S,#{}),
            #{name => unicode:characters_to_binary(N),running => true,
              id => maps:get(<<"device">>,S,null),session => maps:get(<<"state">>,Session,null),
              devices => length(maps:get(<<"devices">>,S,[])),
              muted => maps:get(<<"muted">>,Live,null),microphone => maps:get(<<"microphone">>,Live,null),
              debug => maps:get(<<"debug">>,S,false),version => maps:get(<<"version">>,S,<<"unknown">>)}
    catch throw:{cli_error,_,_} -> #{name => unicode:characters_to_binary(N),running => false}
    end.
status_line(#{running := false,name := N}) -> io_lib:format("~ts  not running~n",[N]);
status_line(#{name := N,session := Session,devices := D,muted := Muted,microphone := Mic,debug := Debug,version := Version}) ->
    io_lib:format("~ts  session ~ts  devices ~b  speaker ~ts  mic ~ts  debug ~ts  version ~ts~n",
        [N,to_text(Session),D,case Muted of true -> "off";false -> "on";_ -> "-" end,
         case Mic of true -> "on";false -> "off";_ -> "-" end,to_text(Debug),Version]).
to_text(V) when is_binary(V) -> V;
to_text(V) -> io_lib:format("~p",[V]).
config_get(A) ->
    Key=unicode:characters_to_binary(maps:get(key,A)),
    case maps:get(mac,A) of
        true ->
            case ba_settings:lookup_file(mac_config_path(),Key) of
                {ok,Result} -> emit(Result);
                {error,Reason} -> fail(2,iolist_to_binary(io_lib:format("~p",[Reason])))
            end;
        false -> emit(maps:get(<<"result">>,request(one_name(A),#{<<"method">> => <<"config">>,<<"key">> => Key})))
    end.
mac_config_path() ->
    Home=filename:join([os:getenv("HOME"),"Library","Application Support","beam-audio","devices"]),
    ba_settings:saved_file(ba_cli_store:default_dir(Home)).
config_set(A) ->
    Key=unicode:characters_to_binary(maps:get(key,A)),
    Value=try json:decode(unicode:characters_to_binary(maps:get(value,A))) catch _:_ -> unicode:characters_to_binary(maps:get(value,A)) end,
    %% With --mac a Device that is not running is fine: only the file changes.
    Running=try maps:get(<<"result">>,request(one_name(A),#{<<"method">> => <<"config">>,<<"key">> => Key,<<"value">> => Value}))
            catch throw:{cli_error,_,_} when map_get(mac,A) -> null end,
    Mac=case maps:get(mac,A) of
        true ->
            Path=mac_config_path(),
            case ba_settings:rewrite(Path,Key,Value) of
                ok -> #{saved => unicode:characters_to_binary(Path),note => <<"Restart the Mac app to apply.">>};
                {error,Reason} -> fail(2,iolist_to_binary(io_lib:format("Mac config not changed: ~p",[Reason])))
            end;
        false -> null
    end,
    emit(#{device => Running,mac => Mac}).
response_time(#{value := Typed}=A) ->
    Text=re:replace(Typed,"^([0-9]+)ms$","\\1",[{return,list}]),
    Value=try list_to_integer(Text) catch error:badarg -> list_to_binary(Text) end,
    Name=one_name(A),
    case ba_response_setting:selection(Value) of
        {automatic,_} ->
            ba_response_setting:controller()=/=undefined orelse fail(2,<<"Automatic response time needs a controller.">>),
            require_feature(Name,<<"automatic_response">>);
        {error,_} -> fail(2,list_to_binary(response_help()));
        _ -> ok
    end,
    emit(request(Name,#{<<"method">> => <<"offset">>,<<"offset_ms">> => Value})).

%% Switching web assets does not change the running Device's installed providers.
require_feature(Name,Feature) ->
    Managed=maps:get(<<"managed">>,request(Name,#{<<"method">> => <<"snapshot">>})),
    lists:member(Feature,maps:get(<<"features">>,Managed,[])) orelse
        fail(1,#{device => list_to_binary(Name),feature => Feature,
                 error => <<"Restart this Device with a launcher that provides the feature.">>}).

%% A Session round: start it as Chat /calibrate does, then wait for this
%% Device's result (kept in memory) or its failure notice in Chat.
calibrate(#{all := true}=A) ->
    Name=one_name(A),
    session_calibration() andalso require_feature(Name,<<"calibration_solver">>),
    Previous=round_id(Name),
    Since=erlang:system_time(second),
    request(Name,#{<<"method">> => <<"send">>,<<"text">> => <<"/calibrate">>}),
    emit(session_round(Name,Previous,Since,erlang:monotonic_time(millisecond)+900000));
calibrate(A) ->
    Name=one_name(A),
    #{<<"result">> := #{<<"id">> := Id}}=request(Name,#{<<"method">> => <<"calibrate_local">>}),
    Reply=request(Name,#{<<"method">> => <<"analysis_result">>,<<"id">> => Id,<<"timeout_ms">> => 120000}),
    emit(maps:get(<<"result">>,Reply)).

%% The same round, but every delay stays as it is until `apply`.
measure_outputs(A) ->
    Name=one_name(A),
    require_feature(Name,<<"calibration_solver">>),
    Previous=round_id(Name),
    Since=erlang:system_time(second),
    request(Name,#{<<"method">> => <<"measure_outputs">>}),
    _=session_round(Name,Previous,Since,erlang:monotonic_time(millisecond)+900000),
    show_speakers(Name,A).
apply_outputs(A) ->
    Name=one_name(A),
    #{<<"result">> := #{<<"round">> := Round}}=request(Name,#{<<"method">> => <<"apply_calibration">>}),
    applied(Name,Round,erlang:monotonic_time(millisecond)+10000),
    show_speakers(Name,A).
applied(Name,Round,Until) ->
    case request(Name,#{<<"method">> => <<"calibration_results">>}) of
        #{<<"result">> := #{<<"applied">> := #{<<"round">> := Round}}} -> ok;
        _ ->
            erlang:monotonic_time(millisecond)<Until orelse
                fail(1,#{device => list_to_binary(Name),error => <<"This Device's own delay could not be worked out from the round, so it did not change.">>}),
            timer:sleep(250),applied(Name,Round,Until)
    end.
%% The others work out their own delays at the same time.
show_speakers(Name,A) -> timer:sleep(1000),ba_cli_endpoints:run(<<"speakers">>,A#{devicename => Name}).

round_id(Name) ->
    case request(Name,#{<<"method">> => <<"calibration_results">>}) of
        #{<<"result">> := #{<<"session">> := #{<<"round">> := Id}}} -> Id;
        _ -> null
    end.
all_heard(Self,#{<<"pairs">> := Pairs,<<"peers">> := Peers}) ->
    Members=lists:usort([D || #{<<"output_device">> := D} <- Pairs])--[Self],
    Members--[D || #{<<"device">> := D} <- Peers]=:=[].
session_round(Name,Previous,Since,Until) ->
    %% Every reply also carries the Device's snapshot, Chat included.
    #{<<"result">> := #{<<"session">> := Round},<<"device">> := Self,<<"messages">> := Messages}=
        request(Name,#{<<"method">> => <<"calibration_results">>}),
    Failed=[T || #{<<"sender">> := S,<<"time">> := At,<<"text">> := <<"Calibration failed. ",T/binary>>} <- Messages,
                 S=:=Self,At>=Since],
    Now=erlang:monotonic_time(millisecond),
    if
        %% Wait for the other members' arrivals too, at most 20 s after this
        %% Device's own result; a member that never reports is left out.
        is_map(Round),map_get(<<"round">>,Round)=/=Previous ->
            case all_heard(Self,Round) orelse Now>=Until of
                true -> Round;
                false -> timer:sleep(1000),session_round(Name,Previous,Since,min(Until,Now+20000))
            end;
        Failed=/=[] -> fail(1,#{device => list_to_binary(Name),error => lists:last(Failed)});
        Now>=Until -> fail(1,#{device => list_to_binary(Name),error => <<"No calibration result within 15 minutes; see the Device's Chat.">>});
        true -> timer:sleep(1000),session_round(Name,Previous,Since,Until)
    end.

stop(A,Method) ->
    Ns=case maps:get(all,A,false) of true -> ba_cli_store:names();false -> names(A) end,
    confirmed(stop,Ns,A),
    emit(stop_names(Ns,Method,timeout(A))).
%% A destructive command that reaches more than one Device needs --yes.
confirmed(Verb,[_,_|_]=Ns,A) ->
    case maps:get(yes,A,false) of
        true -> ok;
        false -> fail(2,#{error => confirmation_required,command => Verb,
            devices => [list_to_binary(N) || N <- Ns],hint => <<"Add --yes to apply it to all of them.">>})
    end;
confirmed(_,_,_) -> ok.
%% The OS processes themselves and everything they started, found by the random
%% instance on their command line (so also one that is still starting or no
%% longer answers), and their records, so nothing stale is left.
kill(A) ->
    Ns=kill_names(A),
    confirmed(kill,Ns,A),
    emit([#{device => list_to_binary(N),state => kill_process(N)} || N <- Ns]).
kill_names(A) ->
    case maps:get(all,A,false) orelse not (maps:is_key(devicename,A) orelse maps:is_key(select,A)) of
        true -> ba_cli_store:names();false -> names(A)
    end.
kill_process(N) -> kill_process(N,fun instance_pids/1).
kill_process(N,FindPids) ->
    case ba_cli_store:read(N) of
        {error,not_running} -> stopped;
        {ok,#{<<"beamvm">> := <<"shared">>}=Shared} ->
            case swarm_cli_device:call(Shared,#{<<"method">> => <<"stop">>}) of
                {ok,#{<<"error">> := null}} -> await_stopped(N,erlang:monotonic_time(millisecond)+10000),stopped;
                {error,Why} when Why=:=enoent;Why=:=econnrefused ->
                    ok=ba_cli_store:remove_records(N),gone;
                _ -> fail(1,shared_device_unavailable)
            end;
        Read ->
            R=case Read of {ok,Record} -> Record;_ -> #{} end,
            Instance=binary_to_list(maps:get(<<"instance">>,R,<<>>)),
            Pids=case re:run(Instance,"^[0-9A-F]{32}$",[{capture,none}]) of
                match -> FindPids(Instance);
                nomatch -> []
            end,
            %% Its children too (the audio engines, under erl_child_setup): they
            %% would end on their own once the VM is gone, but not at once.
            _=case os:type() of
                {win32,_} -> [os:cmd("taskkill /F /T /PID "++P) || P <- Pids];
                _ -> [os:cmd("/bin/kill -KILL "++P) || P <- lists:append([tree(P) || P <- Pids])]
            end,
            _=[ba_cli_store:remove(binary_to_list(S)) || S <- [maps:get(<<"socket">>,R,null)],is_binary(S)],
            ok=ba_cli_store:remove_records(N),
            case Pids of [] -> gone;_ -> killed end
    end.
%% [X]YZ matches XYZ (in pgrep and WQL LIKE) but not the command running the search.
instance_pids(Instance) ->
    Pattern="["++[hd(Instance)]++"]"++tl(Instance),
    case os:type() of
        {win32,_} ->
            Output=os:cmd("powershell -NoProfile -Command \"$ErrorActionPreference='Stop'; "
                          "(Get-CimInstance Win32_Process -Filter 'CommandLine like ''%"++Pattern++"%''').ProcessId; "
                          "Write-Output BA_PROCESS_SCAN_OK\""),
            process_scan_result(Output);
        _ -> pids(os:cmd("pgrep -f '"++Pattern++"'"))
    end.
%% A failed process scan must never be treated as an empty result. Windows
%% CRLF is one grapheme to string:lexemes, so split lines before trimming.
process_scan_result(Output) ->
    Lines=[string:trim(L) || L <- string:split(Output,"\n",all)],
    case lists:member("BA_PROCESS_SCAN_OK",Lines) of
        false -> error(process_discovery_failed);
        true -> pids(Output)
    end.
tree(Pid) -> [Pid|lists:append([tree(C) || C <- pids(os:cmd("pgrep -P "++Pid))])].
%% Only process IDs: an error message from the shell is not a process.
pids(Output) -> [P || P <- string:lexemes(Output,[[$\r,$\n],$\n]),re:run(P,"^[0-9]+$",[{capture,none}])=:=match].
%% Ask every Device first, then wait for them together.
stop_names(Ns,Method,Timeout) ->
    Asked=[try request(N,#{<<"method">> => Method}),N catch throw:{cli_error,_,D} -> #{device => list_to_binary(N),error => D} end || N <- Ns],
    Until=erlang:monotonic_time(millisecond)+Timeout,
    Results=[case N of
        #{} -> N;
        _ -> try await_stopped(N,Until),#{device => list_to_binary(N),state => stopped}
             catch throw:{cli_error,_,D} -> #{device => list_to_binary(N),error => D} end
    end || N <- Asked],
    case lists:any(fun(R) -> maps:is_key(error,R) end,Results) of
        true -> fail(1,#{error => incomplete_stop,devices => Results});false -> Results
    end.
await_stopped(N,Until) ->
    case ba_cli_store:read(N) of
        {error,not_running} -> ok;
        _ -> case erlang:monotonic_time(millisecond)>=Until of
            true -> fail(1,stop_timeout);
            false -> receive after 50 -> ok end,await_stopped(N,Until)
        end
    end.
capabilities("") -> [];
capabilities(Text) -> lists:usort([case string:trim(K) of
    "speaker" -> <<"speaker">>;"mic" -> <<"microphone">>;"broadcast" -> <<"broadcast">>;
    _ -> fail(2,<<"Capabilities: speaker,mic,broadcast.">>) end || K <- string:split(Text,",",all)]).
