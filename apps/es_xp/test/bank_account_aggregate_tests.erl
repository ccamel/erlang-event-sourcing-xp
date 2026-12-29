-module(bank_account_aggregate_tests).

-include_lib("eunit/include/eunit.hrl").

handle_command_test_() ->
    Cases = [
        %% deposits
        {valid_deposit, command(deposit, 100), #{balance => 0},
            {accepted, [#{type => deposited, schema_version => 1, payload => #{amount => 100}}]}},

        {zero_deposit_is_invalid, command(deposit, 0), #{balance => 0},
            {rejected, invalid_command}},

        {negative_deposit_is_invalid, command(deposit, -10), #{balance => 0},
            {rejected, invalid_command}},

        %% withdraws
        {valid_withdraw, command(withdraw, 50), #{balance => 100},
            {accepted, [#{type => withdrawn, schema_version => 1, payload => #{amount => 50}}]}},

        {withdraw_insufficient_funds, command(withdraw, 200), #{balance => 100},
            {rejected, insufficient_funds}},

        {withdraw_zero_is_invalid, command(withdraw, 0), #{balance => 100},
            {rejected, invalid_command}},

        {withdraw_negative_is_invalid, command(withdraw, -10), #{balance => 100},
            {rejected, invalid_command}},

        %% unsupported commands
        {unknown_command_is_invalid, command(foo, 10), #{balance => 42},
            {rejected, invalid_command}},

        {unversioned_deposit, #{type => deposit, payload => #{amount => 10}}, #{balance => 0},
            {rejected, invalid_command}},

        {unsupported_deposit, es_contract_command:new(deposit, 2, #{amount => 10}), #{balance => 0},
            {rejected, invalid_command}},

        {unsupported_withdraw, es_contract_command:new(withdraw, 2, #{amount => 10}),
            #{balance => 100}, {rejected, invalid_command}}
    ],
    [
        {atom_to_list(Name), fun() ->
            ?assertEqual(
                Expected,
                bank_account_aggregate:handle_command(Command, State)
            )
        end}
     || {Name, Command, State, Expected} <- Cases
    ].

command(Type, Amount) ->
    es_contract_command:new(Type, 1, #{amount => Amount}).
