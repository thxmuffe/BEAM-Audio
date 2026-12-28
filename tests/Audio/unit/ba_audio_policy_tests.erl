-module(ba_audio_policy_tests).
-include_lib("eunit/include/eunit.hrl").

microphone_contribution_needs_no_privilege_test() ->
    ?assert(ba_stream_host:may_publish([],<<"microphone">>)),
    ?assertNot(ba_stream_host:may_publish([],<<"default-output">>)),
    ?assertNot(ba_stream_host:may_publish([swarm_privileges:wire(grant)],<<"default-output">>)),
    ?assert(ba_stream_host:may_publish([swarm_privileges:wire(on_air)],<<"default-output">>)).
